# Call credentials (design §6.7, D14, #56). A secret never sits on an object
# a caller holds: saveRDS(), callr, future, mirai, targets and parallel would
# carry it in clear text. It lives in a registry in this namespace, and the
# credentials object holds only the key. A copy unserialised in another
# process finds no secret under that key and refuses the call; it never
# sends the call without them.

#' Call credentials
#'
#' Credentials authenticate a channel's calls without becoming part of the
#' channel. The secret stays in this R session: printing, saving or sending a
#' channel or a credentials object to another process carries only a key, and
#' a copy that reaches another process refuses every call with
#' `zugrpc_error_argument` until it is created again there.
#'
#' `grpc_bearer_token()` sends a fixed token as `authorization: Bearer
#' <token>`. `grpc_call_credentials()` calls `provider` before every call, so
#' a token that expires can be refreshed. Its result is sent and never
#' stored.
#'
#' Credentials need TLS: [grpc_channel()] accepts them for an `https://` URL,
#' or for an `http://` URL whose host is `localhost`, a `127.x.x.x` address
#' or `[::1]`.
#'
#' @param token The token, one non-empty string of printable ASCII.
#' @param provider A function of one argument, the method being called (as
#'   `"/package.Service/Method"`). It returns the metadata to send: a named
#'   character vector or a named list, as `metadata` in [grpc_call()]. A
#'   provider that raises an error fails the call with
#'   `zugrpc_error_unavailable`, the error kept as `parent`, and nothing is
#'   sent.
#'
#' @return A `zugrpc_credentials`, for `credentials` in [grpc_channel()].
#' @seealso [grpc_channel()].
#' @export
#' @examples
#' creds <- grpc_bearer_token("my-token")
#' creds
#' ch <- grpc_channel("https://grpc.example.org:443", credentials = creds)
#' ch
#' grpc_close(ch)
#'
#' # A token read when each call is made, for one that expires:
#' refresh <- grpc_call_credentials(function(method) {
#'   c(authorization = paste("Bearer", Sys.getenv("MY_TOKEN")))
#' })
grpc_bearer_token <- function(token) {
  ok <- is.character(token) &&
    length(token) == 1L &&
    !is.na(token) &&
    nzchar(token) &&
    grepl("^[ -~]*$", token, useBytes = TRUE)
  if (!ok) {
    zugrpc_abort(
      "argument",
      "`token` must be one non-empty string of printable ASCII."
    )
  }
  value <- paste("Bearer", token)
  new_credentials(
    "bearer token",
    function(method) c(authorization = value)
  )
}

#' @rdname grpc_bearer_token
#' @export
grpc_call_credentials <- function(provider) {
  if (!is.function(provider)) {
    zugrpc_abort("argument", "`provider` must be a function of the method.")
  }
  new_credentials("call credentials", provider)
}

#' @export
print.zugrpc_credentials <- function(x, ...) {
  cat(sprintf("<zugrpc_credentials> %s\n", x$kind))
  invisible(x)
}

# The object is an environment so that a finaliser can remove its secret
# when the last reference goes. A copy made by unserialize() is a new
# environment without one, and leaves the registry alone.
new_credentials <- function(kind, provider) {
  key <- credentials_key()
  reg <- credentials_registry()
  assign(key, provider, envir = reg)
  cred <- new.env(parent = emptyenv())
  cred$kind <- kind
  cred$key <- key
  class(cred) <- "zugrpc_credentials"
  reg.finalizer(cred, function(e) forget_credentials(e$key), onexit = TRUE)
  cred
}

credentials_registry <- function() {
  if (is.null(rpc_env$credentials)) {
    rpc_env$credentials <- new.env(parent = emptyenv())
  }
  rpc_env$credentials
}

forget_credentials <- function(key) {
  reg <- credentials_registry()
  if (exists(key, envir = reg, inherits = FALSE)) {
    rm(list = key, envir = reg)
  }
}

# Unique across processes, so that a copy unserialised elsewhere can never
# find another session's secret under its key: the host, the process, this
# session's temporary directory, which R names at random, and a counter. No
# draw from R's random number generator, whose state is the caller's.
credentials_key <- function() {
  rpc_env$credentials_n <- (rpc_env$credentials_n %||% 0) + 1
  paste(
    Sys.info()[["nodename"]],
    Sys.getpid(),
    basename(tempdir()),
    format(rpc_env$credentials_n, scientific = FALSE),
    sep = "/"
  )
}

# The metadata the credentials add to one call, encoded. Raised conditions
# name the method, as every condition of a call does (§9).
credentials_metadata <- function(cred, method) {
  reg <- credentials_registry()
  provider <- if (exists(cred$key, envir = reg, inherits = FALSE)) {
    reg[[cred$key]]
  }
  if (is.null(provider)) {
    zugrpc_abort(
      "argument",
      paste0(
        "The channel's credentials are not in this R session: they are ",
        "never saved or sent to another process. Create the channel again ",
        "here."
      ),
      method = method
    )
  }
  value <- tryCatch(
    provider(method),
    error = function(cnd) {
      status_abort(
        "UNAVAILABLE",
        paste0("call credentials failed: ", conditionMessage(cnd)),
        method = method,
        parent = cnd
      )
    }
  )
  if (length(value) == 0L) {
    zugrpc_abort(
      "argument",
      "The credentials provider returned no metadata.",
      method = method
    )
  }
  metadata_encode(value)
}

# Credentials need a channel no one can read: TLS, or a loopback host, as
# grpc-go, grpcio and grpc-js insist.
check_credentials_transport <- function(target) {
  if (target$tls || is_loopback(target$host)) {
    return(invisible(TRUE))
  }
  zugrpc_abort(
    "argument",
    paste0(
      "`credentials` need an https:// URL, or an http:// URL to localhost, ",
      "127.x.x.x or [::1]."
    )
  )
}

is_loopback <- function(host) {
  host <- tolower(host)
  host == "localhost" ||
    host == "[::1]" ||
    grepl("^127\\.[0-9]{1,3}\\.[0-9]{1,3}\\.[0-9]{1,3}$", host)
}

`%||%` <- function(x, y) if (is.null(x)) y else x
