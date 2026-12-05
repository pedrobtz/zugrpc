# Call credentials (design §6.7, D14, #56). The oracle for "the secret is
# never on an object" is has_secret(): the serialised bytes of every object a
# caller can hold must not contain the token.

test_that("a bearer token reaches the server as authorization", {
  m <- mock_channel(grpc_response(), credentials = grpc_bearer_token("tok-1"))
  grpc_call(m$channel, "/test.S/M", raw())
  expect_identical(
    sent_header(m$seen$requests[[1L]], "authorization"),
    "Bearer tok-1"
  )
})

test_that("no object a caller holds carries the token", {
  ok <- secret_channel(
    grpc_response(stream_body(as.raw(1))),
    credentials = grpc_bearer_token(test_secret())
  )
  failing <- secret_channel(
    grpc_response(trailers = c("grpc-status" = "7")),
    credentials = grpc_bearer_token(test_secret())
  )
  cred <- ok$channel$credentials
  expect_false(has_secret(cred))
  expect_false(has_secret(ok$channel))

  res <- grpc_call(ok$channel, "/test.S/M", raw())
  expect_false(has_secret(res))

  st <- grpc_stream(ok$channel, "/test.S/M", raw())
  # Open: the channel holds the stream's response too.
  expect_false(has_secret(st))
  expect_false(has_secret(ok$channel))

  cnd <- tryCatch(
    grpc_call(failing$channel, "/test.S/M", raw()),
    error = identity
  )
  expect_s3_class(cnd, "zugrpc_error_permission_denied")
  expect_false(has_secret(cnd))

  st2 <- grpc_stream(failing$channel, "/test.S/M", raw())
  cnd2 <- tryCatch(
    repeat {
      if (is.null(st2$next_message())) break
    },
    error = identity
  )
  expect_s3_class(cnd2, "zugrpc_error_permission_denied")
  expect_false(has_secret(cnd2))
  expect_false(has_secret(st2))

  # The oracle sees a token where one is.
  expect_identical(
    sent_secret(ok, 1L, "authorization"),
    paste("Bearer", test_secret())
  )
})

test_that("a provider's captured token is not carried either", {
  token <- test_secret()
  m <- secret_channel(
    grpc_response(),
    credentials = grpc_call_credentials(function(method) {
      c(authorization = paste("Bearer", token))
    })
  )
  grpc_call(m$channel, "/test.S/M", raw())
  expect_identical(
    sent_secret(m, 1L, "authorization"),
    paste("Bearer", test_secret())
  )
  expect_false(has_secret(m$channel))
})

test_that("a stream does not keep per-call metadata either", {
  m <- secret_channel(grpc_response())
  st <- grpc_stream(
    m$channel,
    "/test.S/M",
    raw(),
    metadata = c(authorization = paste("Bearer", test_secret()))
  )
  expect_identical(
    sent_secret(m, 1L, "authorization"),
    paste("Bearer", test_secret())
  )
  expect_false(has_secret(st))
  expect_false(has_secret(m$channel))
  expect_identical(st$next_message(), raw())
  expect_null(st$next_message())
})

test_that("the provider runs before every call, with the method", {
  calls <- character()
  n <- 0L
  m <- mock_channel(
    grpc_response(),
    credentials = grpc_call_credentials(function(method) {
      calls <<- c(calls, method)
      n <<- n + 1L
      c(authorization = paste0("Bearer t", n))
    })
  )
  grpc_call(m$channel, "/test.S/A", raw())
  grpc_call(m$channel, "/test.S/B", raw())
  st <- grpc_stream(m$channel, "/test.S/C", raw())
  expect_identical(calls, c("/test.S/A", "/test.S/B", "/test.S/C"))
  sent <- vapply(m$seen$requests, sent_header, "", name = "authorization")
  expect_identical(sent, c("Bearer t1", "Bearer t2", "Bearer t3"))
})

test_that("a copy without its secret refuses the call and sends nothing", {
  m <- mock_channel(grpc_response(), credentials = grpc_bearer_token("tok"))
  copy <- suppressWarnings(unserialize(serialize(m$channel, NULL)))
  # What another process sees: the key, and no secret under it.
  forget_credentials(m$channel$credentials$key)
  expect_error(
    grpc_call(copy, "/test.S/M", raw()),
    class = "zugrpc_error_argument"
  )
  expect_error(
    grpc_stream(copy, "/test.S/M", raw()),
    class = "zugrpc_error_argument"
  )
  expect_length(m$seen$requests, 0L)
})

test_that("a provider error is UNAVAILABLE, keeps its cause, sends nothing", {
  m <- mock_channel(
    grpc_response(),
    credentials = grpc_call_credentials(function(method) stop("expired"))
  )
  cnd <- tryCatch(grpc_call(m$channel, "/test.S/M", raw()), error = identity)
  expect_s3_class(cnd, "zugrpc_error_unavailable")
  expect_identical(conditionMessage(cnd$parent), "expired")
  expect_identical(cnd$method, "/test.S/M")
  expect_length(m$seen$requests, 0L)
})

test_that("a provider's metadata keeps the metadata rules", {
  provide <- function(value) {
    mock_channel(
      grpc_response(),
      credentials = grpc_call_credentials(function(method) value)
    )
  }
  for (value in list(NULL, character(), "Bearer x", c("grpc-x" = "1"))) {
    m <- provide(value)
    expect_error(
      grpc_call(m$channel, "/test.S/M", raw()),
      class = "zugrpc_error_argument"
    )
    expect_length(m$seen$requests, 0L)
  }
  m <- provide(list("x-token-bin" = as.raw(c(0, 255))))
  grpc_call(m$channel, "/test.S/M", raw())
  expect_identical(sent_header(m$seen$requests[[1L]], "x-token-bin"), "AP8")
})

test_that("credential metadata replaces no header and no call metadata", {
  cred <- grpc_call_credentials(function(method) c("x-api-key" = "k"))
  m <- mock_channel(
    grpc_response(),
    headers = c("X-Api-Key" = "h"),
    credentials = cred
  )
  expect_error(
    grpc_call(m$channel, "/test.S/M", raw()),
    class = "zugrpc_error_argument"
  )
  m <- mock_channel(grpc_response(), credentials = grpc_bearer_token("t"))
  expect_error(
    grpc_call(
      m$channel,
      "/test.S/M",
      raw(),
      metadata = c(Authorization = "Bearer other")
    ),
    class = "zugrpc_error_argument"
  )
  expect_length(m$seen$requests, 0L)
})

test_that("a channel refuses authorization in its headers", {
  for (name in c("authorization", "Authorization", "AUTHORIZATION")) {
    expect_error(
      grpc_channel(
        "http://localhost:50051",
        headers = stats::setNames("Bearer x", name)
      ),
      class = "zugrpc_error_argument"
    )
  }
})

test_that("a channel refuses a client that sets authorization", {
  client <- zuhttp::zu_client(headers = c(Authorization = "Bearer x"))
  expect_error(
    grpc_channel("http://localhost:50051", client = client),
    class = "zugrpc_error_argument"
  )
})

test_that("credentials need TLS or a loopback host", {
  cred <- grpc_bearer_token("t")
  for (url in c(
    "http://example.org:50051",
    "http://10.0.0.1:50051",
    "http://128.0.0.1:50051",
    "http://localhost.example.org:50051",
    "http://[::2]:50051"
  )) {
    expect_error(
      grpc_channel(url, credentials = cred),
      class = "zugrpc_error_argument"
    )
  }
  for (url in c(
    "https://example.org:443",
    "http://localhost:50051",
    "http://LOCALHOST:50051",
    "http://127.0.0.1:50051",
    "http://127.255.0.9:50051",
    "http://[::1]:50051"
  )) {
    ch <- grpc_channel(url, credentials = cred)
    expect_s3_class(ch, "zugrpc_channel")
    grpc_close(ch)
  }
})

test_that("printing shows the kind of credentials, never the secret", {
  cred <- grpc_bearer_token(test_secret())
  out <- capture.output(print(cred))
  expect_identical(out, "<zugrpc_credentials> bearer token")
  ch <- grpc_channel("https://example.org:443", credentials = cred)
  out <- capture.output(print(ch))
  expect_true("  auth:      bearer token" %in% out)
  expect_false(any(grepl(test_secret(), out, fixed = TRUE)))
  expect_false(any(grepl(
    test_secret(),
    capture.output(str(as.list.environment(ch)))
  )))
  grpc_close(ch)
})

test_that("no zugrpc function carries the secret, kept source or not", {
  # With R_KEEP_PKG_SOURCE=yes, as CI installs, a function's source
  # reference reaches environments from the package's lazy-load database;
  # the registry must not be one of them (#56).
  cred <- grpc_bearer_token(test_secret())
  expect_true(exists(
    cred$key,
    envir = credentials_registry(),
    inherits = FALSE
  ))
  for (fn in list(
    grpc_close,
    grpc_channel,
    grpc_stream,
    credentials_metadata
  )) {
    expect_false(has_secret(fn))
  }
})

test_that("a forked child authenticates from its copy of the registry", {
  skip_on_os("windows")
  cred <- grpc_bearer_token("t")
  job <- parallel::mcparallel(credentials_metadata(cred, "/test.S/M"))
  got <- parallel::mccollect(job)[[1L]]
  expect_identical(got, c(authorization = "Bearer t"))
  # The child's exit leaves the parent's entry alone.
  expect_identical(
    credentials_metadata(cred, "/test.S/M"),
    c(authorization = "Bearer t")
  )
})

test_that("the secret is forgotten with the last reference", {
  local({
    cred <- grpc_bearer_token("t")
    key <- cred$key
    expect_true(exists(key, envir = credentials_registry(), inherits = FALSE))
    rm(cred)
    gc()
    expect_false(exists(key, envir = credentials_registry(), inherits = FALSE))
  })
})

test_that("keys are unique and leave the caller's random state alone", {
  withr::local_seed(1)
  seed <- .Random.seed
  a <- grpc_bearer_token("t")
  b <- grpc_bearer_token("t")
  expect_false(identical(a$key, b$key))
  expect_true(grepl(as.character(Sys.getpid()), a$key, fixed = TRUE))
  expect_identical(.Random.seed, seed)
})

test_that("tokens and providers are validated", {
  for (token in list(NA_character_, "", c("a", "b"), 1, "a\nb", "a\r\nb")) {
    expect_error(grpc_bearer_token(token), class = "zugrpc_error_argument")
  }
  expect_error(grpc_call_credentials("x"), class = "zugrpc_error_argument")
  expect_error(
    grpc_channel("https://example.org:443", credentials = "Bearer x"),
    class = "zugrpc_error_argument"
  )
})
