#' @keywords internal
"_PACKAGE"

## usethis namespace: start
## usethis namespace: end
NULL

# Built once per session and shared by the package: the descriptor pool of
# R/details.R and the user agent of R/channel.R.
rpc_env <- new.env(parent = emptyenv())

# The registry of call credentials (R/credentials.R), made by .onLoad. Not in
# rpc_env: an environment that existed when the package was built is written
# to its lazy-load database, and with R_KEEP_PKG_SOURCE=yes every function's
# source reference reaches it, so serialising any zugrpc closure would carry
# the secrets (#56). One made at load time is reachable only through the
# namespace, which serialize() writes by name.
credential_store <- NULL

.onLoad <- function(libname, pkgname) {
  assign(
    "credential_store",
    new.env(parent = emptyenv()),
    envir = asNamespace(pkgname)
  )
}
