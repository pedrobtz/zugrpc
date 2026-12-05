# Recorded responses from grpc-go's interop server ------------------------

test_that("an EmptyCall sends the recorded request and returns OK", {
  fx <- read_fixture("empty")
  m <- replay_channel(fx)
  res <- grpc_call(m$channel, fx$request$method, raw())

  expect_identical(res$message, raw())
  expect_identical(res$status, "OK")
  expect_length(res$headers, 0L)

  req <- m$seen$requests[[1L]]
  expect_identical(req$method, "POST")
  expect_identical(req$url, paste0("http://localhost:50051", fx$request$method))
  expect_identical(req$body, fx$request$body)
  expect_identical(sent_header(req, "te"), "trailers")
  expect_identical(sent_header(req, "content-type"), "application/grpc+proto")
  expect_identical(sent_header(req, "grpc-accept-encoding"), "identity")
  expect_match(sent_header(req, "user-agent"), "^zugrpc/[0-9.]+ zuhttp/")
  expect_length(sent_header(req, "grpc-timeout"), 0L)
})

test_that("a UnaryCall returns the one response message", {
  fx <- read_fixture("ok")
  m <- replay_channel(fx)
  request <- fx$request$body[-(1:5)]
  res <- grpc_call(m$channel, fx$request$method, request)

  expect_identical(m$seen$requests[[1L]]$body, fx$request$body)
  expect_identical(res$message, fx$response$body[-(1:5)])
  expect_identical(res$status, "OK")
  # endpoint-load-metrics-bin is metadata; grpc-status is not.
  expect_named(res$trailers, "endpoint-load-metrics-bin")
})

test_that("metadata goes out encoded and comes back decoded", {
  fx <- read_fixture("metadata")
  m <- replay_channel(fx)
  res <- grpc_call(
    m$channel,
    fx$request$method,
    fx$request$body[-(1:5)],
    metadata = list(
      "X-Grpc-Test-Echo-Initial" = "test_initial_metadata_value",
      "x-grpc-test-echo-trailing-bin" = as.raw(c(0xab, 0xab, 0xab))
    )
  )

  req <- m$seen$requests[[1L]]
  expect_identical(
    sent_header(req, "x-grpc-test-echo-initial"),
    "test_initial_metadata_value"
  )
  expect_identical(sent_header(req, "x-grpc-test-echo-trailing-bin"), "q6ur")

  expect_identical(
    res$headers,
    list("x-grpc-test-echo-initial" = "test_initial_metadata_value")
  )
  expect_identical(
    res$trailers[["x-grpc-test-echo-trailing-bin"]],
    as.raw(c(0xab, 0xab, 0xab))
  )
})

test_that("every non-OK status raises its own class, from Trailers-Only", {
  codes <- grpc_status_codes()
  for (code in 1:16) {
    fx <- read_fixture(sprintf("status-%02d", code))
    m <- replay_channel(fx)
    name <- codes$name[codes$code == code]
    cnd <- expect_error(
      grpc_call(m$channel, fx$request$method, fx$request$body[-(1:5)]),
      class = paste0("zugrpc_error_", tolower(name)),
      info = name
    )
    expect_s3_class(cnd, c("zugrpc_error_status", "zugrpc_error"))
    expect_identical(cnd$grpc_status, name, info = name)
    expect_identical(cnd$grpc_code, code, info = name)
    expect_identical(cnd$grpc_message, sprintf("status %d", code), info = name)
    expect_identical(cnd$http_status, 200L, info = name)
    expect_identical(cnd$method, fx$request$method, info = name)
  }
})

test_that("grpc-message is percent-decoded as UTF-8", {
  fx <- read_fixture("special-message")
  m <- replay_channel(fx)
  cnd <- expect_error(
    grpc_call(m$channel, fx$request$method, fx$request$body[-(1:5)]),
    class = "zugrpc_error_unknown"
  )
  expect_identical(
    cnd$grpc_message,
    "\t\ntest with whitespace\r\nand Unicode BMP \u263a and non-BMP \U0001f608\t\n"
  )
})

test_that("an unknown method or service is UNIMPLEMENTED", {
  for (name in c("unimplemented-method", "unimplemented-service")) {
    fx <- read_fixture(name)
    m <- replay_channel(fx)
    expect_error(
      grpc_call(m$channel, fx$request$method, raw()),
      class = "zugrpc_error_unimplemented"
    )
  }
})

# Request building ---------------------------------------------------------

test_that("a deadline becomes grpc-timeout and the request's timeout", {
  m <- mock_channel(grpc_response())
  grpc_call(m$channel, "/a.B/C", raw(), deadline = 1.5)
  req <- m$seen$requests[[1L]]
  expect_identical(sent_header(req, "grpc-timeout"), "1500000u")
  expect_identical(request_timeout(req), 1.5)

  expect_error(
    grpc_call(m$channel, "/a.B/C", raw(), deadline = -1),
    class = "zugrpc_error_argument"
  )
})

test_that("no deadline sets no local timeout, not zuhttp's default", {
  m <- mock_channel(grpc_response())
  grpc_call(m$channel, "/a.B/C", raw())
  grpc_stream(m$channel, "/a.B/C", raw())
  for (req in m$seen$requests) {
    expect_identical(request_timeout(req), Inf)
  }
})

test_that("a deadline under a millisecond still bounds the request", {
  # zuhttp counts in whole milliseconds and reads 0 as "its default".
  m <- mock_channel(grpc_response())
  grpc_call(m$channel, "/a.B/C", raw(), deadline = 0.0004)
  expect_identical(request_timeout(m$seen$requests[[1L]]), 0.001)
})

test_that("call metadata replaces a channel header of the same name", {
  m <- mock_channel(
    grpc_response(),
    headers = c("x-tenant" = "a", "x-team" = "r")
  )
  grpc_call(
    m$channel,
    "/a.B/C",
    raw(),
    metadata = c("X-Tenant" = "b")
  )
  req <- m$seen$requests[[1L]]
  expect_identical(sent_header(req, "x-tenant"), "b")
  expect_identical(sent_header(req, "x-team"), "r")
})

test_that("bad arguments fail before anything is sent", {
  m <- mock_channel(grpc_response())
  expect_error(
    grpc_call(m$channel, "a.B/C", raw()),
    class = "zugrpc_error_argument"
  )
  expect_error(
    grpc_call(m$channel, "/a.B/C", "text"),
    class = "zugrpc_error_argument"
  )
  expect_error(
    grpc_call(m$channel, "/a.B/C", raw(), metadata = c(te = "x")),
    class = "zugrpc_error_argument"
  )
  expect_error(
    grpc_call(list(), "/a.B/C", raw()),
    class = "zugrpc_error_argument"
  )
  expect_length(m$seen$requests, 0L)
})

# Status without a well-behaved server -------------------------------------

test_that("a status in trailers after a message wins over the message", {
  m <- mock_channel(grpc_response(
    body = wire_message(as.raw(1:3)),
    trailers = c("grpc-status" = "14", "grpc-message" = "going%20away")
  ))
  cnd <- expect_error(
    grpc_call(m$channel, "/a.B/C", raw()),
    class = "zugrpc_error_unavailable"
  )
  expect_identical(cnd$grpc_message, "going away")
})

test_that("a non-200 HTTP status with no grpc-status maps to a gRPC status", {
  cases <- c(
    "400" = "internal",
    "401" = "unauthenticated",
    "403" = "permission_denied",
    "404" = "unimplemented",
    "429" = "unavailable",
    "502" = "unavailable",
    "503" = "unavailable",
    "504" = "unavailable",
    "500" = "unknown"
  )
  for (http in names(cases)) {
    m <- mock_channel(grpc_response(
      body = charToRaw("nope"),
      trailers = NULL,
      headers = c("content-type" = "text/plain"),
      status = as.integer(http)
    ))
    cnd <- expect_error(
      grpc_call(m$channel, "/a.B/C", raw()),
      class = paste0("zugrpc_error_", cases[[http]]),
      info = http
    )
    expect_identical(cnd$http_status, as.integer(http), info = http)
  }
})

test_that("a grpc-status beats the HTTP status", {
  m <- mock_channel(grpc_response(
    body = raw(),
    trailers = NULL,
    headers = c("content-type" = "application/grpc", "grpc-status" = "5"),
    status = 503L
  ))
  expect_error(
    grpc_call(m$channel, "/a.B/C", raw()),
    class = "zugrpc_error_not_found"
  )
})

test_that("a completed response with no grpc-status is INTERNAL", {
  m <- mock_channel(grpc_response(trailers = NULL))
  cnd <- expect_error(
    grpc_call(m$channel, "/a.B/C", raw()),
    class = "zugrpc_error_internal"
  )
  expect_identical(cnd$grpc_message, "missing grpc-status in trailers")
})

# Hostile input (design §10) ----------------------------------------------

test_that("two messages on a unary call are a protocol error", {
  m <- mock_channel(grpc_response(
    body = c(wire_message(as.raw(1)), wire_message(as.raw(2)))
  ))
  expect_error(
    grpc_call(m$channel, "/a.B/C", raw()),
    class = "zugrpc_error_protocol"
  )
})

test_that("no message, or a truncated one, is a protocol error", {
  for (body in list(raw(), wire_message(as.raw(1:9))[1:7])) {
    m <- mock_channel(grpc_response(body = body))
    expect_error(
      grpc_call(m$channel, "/a.B/C", raw()),
      class = "zugrpc_error_protocol"
    )
  }
})

test_that("a declared length above max_message is RESOURCE_EXHAUSTED", {
  m <- mock_channel(
    grpc_response(body = wire_message(raw(11))),
    max_message = 10
  )
  expect_error(
    grpc_call(m$channel, "/a.B/C", raw()),
    class = "zugrpc_error_resource_exhausted"
  )
})

test_that("a compressed flag with no grpc-encoding is a protocol error", {
  m <- mock_channel(grpc_response(body = wire_message(as.raw(1), flag = 1L)))
  expect_error(
    grpc_call(m$channel, "/a.B/C", raw()),
    class = "zugrpc_error_protocol"
  )

  m <- mock_channel(grpc_response(
    body = wire_message(as.raw(1), flag = 1L),
    headers = c("content-type" = "application/grpc", "grpc-encoding" = "gzip")
  ))
  expect_error(
    grpc_call(m$channel, "/a.B/C", raw()),
    class = "zugrpc_error_unimplemented"
  )
})

test_that("text/html with status 200 is a protocol error with the body", {
  page <- charToRaw(strrep("<html>", 400))
  m <- mock_channel(grpc_response(
    body = page,
    trailers = NULL,
    headers = c("Content-Type" = "text/html; charset=utf-8")
  ))
  cnd <- expect_error(
    grpc_call(m$channel, "/a.B/C", raw()),
    class = "zugrpc_error_protocol"
  )
  expect_identical(cnd$content_type, "text/html; charset=utf-8")
  expect_identical(cnd$body, page[1:1024])
})

test_that("bad -bin metadata from a server is a warning, never the outcome", {
  # An error status keeps its class.
  m <- mock_channel(grpc_response(
    trailers = c("grpc-status" = "14", "grpc-message" = "down", "x-bin" = "!!")
  ))
  expect_warning(
    cnd <- expect_error(
      grpc_call(m$channel, "/a.B/C", raw()),
      class = "zugrpc_error_unavailable"
    ),
    class = "zugrpc_warning_metadata"
  )
  expect_identical(cnd$method, "/a.B/C")

  # A successful call still succeeds, whether the value is in the headers or
  # the trailers, and warns once for each.
  m <- mock_channel(grpc_response(
    headers = c("content-type" = "application/grpc", "h-bin" = "!!"),
    trailers = c("grpc-status" = "0", "t-bin" = "!!", "t" = "v")
  ))
  warnings <- 0L
  res <- withCallingHandlers(
    grpc_call(m$channel, "/a.B/C", raw()),
    zugrpc_warning_metadata = function(w) {
      warnings <<- warnings + 1L
      invokeRestart("muffleWarning")
    }
  )
  expect_identical(warnings, 2L)
  expect_identical(res$status, "OK")
  expect_identical(res$trailers, list(t = "v"))
})

test_that("every failure of a call carries its method and HTTP status", {
  responses <- list(
    html = grpc_response(
      body = charToRaw("<html>"),
      trailers = NULL,
      headers = c("content-type" = "text/html")
    ),
    flag = grpc_response(body = wire_message(as.raw(1), flag = 1L)),
    gzip = grpc_response(
      body = wire_message(as.raw(1), flag = 1L),
      headers = c("content-type" = "application/grpc", "grpc-encoding" = "gzip")
    ),
    big = grpc_response(body = wire_message(raw(11)))
  )
  for (name in names(responses)) {
    m <- mock_channel(responses[[name]], max_message = 10)
    cnd <- expect_error(grpc_call(m$channel, "/a.B/C", raw()), info = name)
    expect_identical(cnd$method, "/a.B/C", info = name)
    expect_identical(cnd$http_status, 200L, info = name)
  }
})

test_that("a status condition carries the response's metadata", {
  respond <- grpc_response(
    body = raw(),
    headers = c("content-type" = "application/grpc", "x-h" = "1"),
    trailers = c("grpc-status" = "5", "x-t" = "2", "x-t-bin" = "AQI")
  )
  m <- mock_channel(respond)
  cnd <- expect_error(
    grpc_call(m$channel, "/a.B/C", raw()),
    class = "zugrpc_error_not_found"
  )
  expect_identical(cnd$headers, list("x-h" = "1"))
  expect_identical(cnd$trailers, list("x-t" = "2", "x-t-bin" = as.raw(1:2)))

  m <- mock_channel(respond)
  st <- grpc_stream(m$channel, "/a.B/C", raw())
  cnd <- expect_error(st$next_message(), class = "zugrpc_error_not_found")
  expect_identical(cnd$headers, list("x-h" = "1"))
  expect_identical(cnd$trailers, list("x-t" = "2", "x-t-bin" = as.raw(1:2)))

  m <- mock_channel(grpc_response(
    body = raw(),
    headers = c("content-type" = "text/plain", "x-h" = "1"),
    trailers = NULL,
    status = 503L
  ))
  cnd <- expect_error(
    grpc_call(m$channel, "/a.B/C", raw()),
    class = "zugrpc_error_unavailable"
  )
  expect_identical(cnd$headers, list("x-h" = "1"))
})

test_that("a caller's user-agent goes before zugrpc's", {
  m <- mock_channel(grpc_response(), headers = c("user-agent" = "chan/1"))
  grpc_call(m$channel, "/a.B/C", raw())
  grpc_call(m$channel, "/a.B/C", raw(), metadata = c("User-Agent" = "me/2"))
  ua <- vapply(
    m$seen$requests,
    function(req) sent_header(req, "user-agent"),
    character(1)
  )
  expect_match(ua[1], "^chan/1 zugrpc/[0-9.]+ zuhttp/")
  expect_match(ua[2], "^me/2 zugrpc/[0-9.]+ zuhttp/")
})

test_that("a header grpc-status counts only when there is no body", {
  # Trailers-Only means headers and no body; with a body, the trailers
  # decide (§6.2).
  m <- mock_channel(grpc_response(
    body = wire_message(as.raw(1)),
    headers = c("content-type" = "application/grpc", "grpc-status" = "5"),
    trailers = c("grpc-status" = "0")
  ))
  expect_identical(grpc_call(m$channel, "/a.B/C", raw())$message, as.raw(1))
})

test_that("content-type is matched case-insensitively, and must be there", {
  m <- mock_channel(grpc_response(
    headers = c("content-type" = "Application/GRPC+proto")
  ))
  expect_identical(grpc_call(m$channel, "/a.B/C", raw())$status, "OK")

  m <- mock_channel(grpc_response(headers = c("x-h" = "1")))
  cnd <- expect_error(
    grpc_call(m$channel, "/a.B/C", raw()),
    class = "zugrpc_error_protocol"
  )
  expect_null(cnd$content_type)
})

test_that("past max_message, what the headers say still decides (#79)", {
  page <- charToRaw(strrep("x", 300))
  m <- mock_channel(
    grpc_response(
      body = page,
      headers = c("content-type" = "text/html"),
      trailers = NULL,
      status = 503L
    ),
    max_message = 100
  )
  cnd <- expect_error(
    grpc_call(m$channel, "/a.B/C", raw()),
    class = "zugrpc_error_unavailable"
  )
  expect_identical(cnd$http_status, 503L)

  m <- mock_channel(
    grpc_response(
      body = page,
      headers = c("content-type" = "text/html"),
      trailers = NULL
    ),
    max_message = 100
  )
  expect_error(
    grpc_call(m$channel, "/a.B/C", raw()),
    class = "zugrpc_error_protocol"
  )

  m <- mock_channel(
    grpc_response(body = wire_message(raw(101))),
    max_message = 100
  )
  cnd <- expect_error(
    grpc_call(m$channel, "/a.B/C", raw()),
    class = "zugrpc_error_resource_exhausted"
  )
  expect_identical(cnd$http_status, 200L)
  expect_identical(cnd$method, "/a.B/C")
})

test_that("max_message is straddled on the unary path", {
  for (n in 99:101) {
    m <- mock_channel(
      grpc_response(body = wire_message(raw(n))),
      max_message = 100
    )
    if (n <= 100) {
      expect_length(grpc_call(m$channel, "/a.B/C", raw())$message, n)
    } else {
      expect_error(
        grpc_call(m$channel, "/a.B/C", raw()),
        class = "zugrpc_error_resource_exhausted"
      )
    }
  }
})

# What a request carries, whatever the caller's names and client --------

test_that("metadata named like zu_headers()'s argument is sent (#81)", {
  for (name in c("r", "re", "req", "req-x")) {
    m <- mock_channel(grpc_response())
    md <- stats::setNames(list("v"), name)
    grpc_call(m$channel, "/a.B/C", raw(), metadata = md)
    expect_identical(sent_header(m$seen$requests[[1L]], name), "v", info = name)

    m <- mock_channel(grpc_response(), headers = md)
    grpc_call(m$channel, "/a.B/C", raw())
    expect_identical(sent_header(m$seen$requests[[1L]], name), "v", info = name)
  }
})

test_that("a repeated metadata name is an argument error, nothing sent (#82)", {
  m <- mock_channel(grpc_response())
  repeats <- list(
    c(A = "1", a = "2"),
    list("k-bin" = as.raw(1), "k-bin" = as.raw(2)),
    c("user-agent" = "one", "user-agent" = "two")
  )
  for (md in repeats) {
    expect_error(
      grpc_call(m$channel, "/a.B/C", raw(), metadata = md),
      class = "zugrpc_error_argument"
    )
  }
  expect_length(m$seen$requests, 0L)
  # Channel headers are refused when the channel is made, not at each call.
  expect_error(
    grpc_channel("http://localhost:1", headers = c(x = "1", X = "2")),
    class = "zugrpc_error_argument"
  )
})

test_that("an empty user-agent adds nothing to zugrpc's own", {
  m <- mock_channel(grpc_response())
  grpc_call(m$channel, "/a.B/C", raw(), metadata = c("user-agent" = ""))
  expect_match(sent_header(m$seen$requests[[1L]], "user-agent"), "^zugrpc/")
  grpc_call(m$channel, "/a.B/C", raw(), metadata = c("user-agent" = "app/1"))
  expect_match(
    sent_header(m$seen$requests[[2L]], "user-agent"),
    "^app/1 zugrpc/"
  )
})

test_that("the transport's body headers are reserved (#83)", {
  for (name in c("content-length", "Accept-Encoding")) {
    expect_error(
      metadata_encode(stats::setNames(list("1"), name)),
      class = "zugrpc_error_argument",
      info = name
    )
  }
})

test_that("a client's query and reserved headers stay out of requests (#83)", {
  seen <- new.env()
  fake <- zuhttp::zu_mock_transport(function(req) {
    seen$req <- req
    grpc_response()(req)
  })
  ch <- grpc_channel(
    "http://localhost:50051",
    client = zuhttp::zu_client(transport = fake, query = list(q = "1"))
  )
  grpc_call(ch, "/a.B/C", raw())
  expect_identical(seen$req$url, "http://localhost:50051/a.B/C")

  for (name in c("grpc-timeout", "te", "content-length")) {
    expect_error(
      grpc_channel(
        "http://localhost:50051",
        client = zuhttp::zu_client(headers = stats::setNames("1", name))
      ),
      class = "zugrpc_error_argument",
      info = name
    )
  }
  # A header that is not reserved is the caller's to send.
  ch <- grpc_channel(
    "http://localhost:50051",
    client = zuhttp::zu_client(
      transport = fake,
      headers = c("x-api-version" = "a")
    )
  )
  grpc_call(ch, "/a.B/C", raw())
  expect_identical(sent_header(seen$req, "x-api-version"), "a")
})

test_that("the channel's client decodes no HTTP content coding (#83)", {
  ch <- grpc_channel("http://localhost:1")
  expect_false(client_setting(ch$client, "decode"))
  expect_false(client_setting(ch$stream_client, "decode"))
})

test_that("the 1 ms local timeout floor is straddled (#71)", {
  # zuhttp counts whole milliseconds and reads 0 as its default.
  m <- mock_channel(grpc_response())
  for (d in c(0.0009, 0.001, 0.0011)) {
    grpc_call(m$channel, "/a.B/C", raw(), deadline = d)
  }
  got <- vapply(m$seen$requests, request_timeout, numeric(1))
  expect_identical(got[1:2], c(0.001, 0.001))
  expect_gt(got[3], 0.001)
  expect_lte(got[3], 0.0011)
})

test_that("grpc-status is straddled at nine digits, with the second cases (#72)", {
  # statuscodes.md: a code outside the table is UNKNOWN; zugrpc reads a
  # value that is not a decimal of at most nine digits as malformed.
  table <- c(
    "0" = "OK",
    "016" = "UNAUTHENTICATED",
    "17" = "UNKNOWN",
    "999999999" = "UNKNOWN",
    "1000000000" = "INTERNAL",
    "-1" = "INTERNAL",
    "+1" = "INTERNAL",
    " 1" = "INTERNAL",
    "1 " = "INTERNAL",
    "1e0" = "INTERNAL"
  )
  for (value in names(table)) {
    expect_identical(
      status_from_header(value)$name,
      table[[value]],
      info = value
    )
  }
  m <- mock_channel(grpc_response(trailers = c("grpc-status" = "1000000000")))
  expect_error(
    grpc_call(m$channel, "/a.B/C", raw()),
    class = "zugrpc_error_internal"
  )
  m <- mock_channel(grpc_response(trailers = c("grpc-status" = "999999999")))
  expect_error(
    grpc_call(m$channel, "/a.B/C", raw()),
    class = "zugrpc_error_unknown"
  )
})

test_that("a unary not-gRPC condition keeps 1 KiB, straddled (#74)", {
  for (n in c(1023, 1024, 1025)) {
    page <- as.raw(rep(0x41, n))
    m <- mock_channel(grpc_response(
      body = page,
      trailers = NULL,
      headers = c("content-type" = "text/html")
    ))
    cnd <- expect_error(
      grpc_call(m$channel, "/a.B/C", raw()),
      class = "zugrpc_error_protocol"
    )
    expect_identical(cnd$body, page[seq_len(min(n, 1024))], info = n)
  }
})

test_that("a request is the same under a hostile session (#62)", {
  # format(), paste() and sprintf() follow these options and the locale;
  # what zuhttp is handed must not.
  build <- function() {
    m <- mock_channel(
      grpc_response(),
      headers = c("x-tenant" = "t"),
      credentials = grpc_bearer_token("t")
    )
    for (d in c(1e-9, 0.1, 1000, 1e6, 1e9, 1e12)) {
      grpc_call(
        m$channel,
        "/a.B/C",
        as.raw(0:255),
        metadata = list(
          "x-trace-bin" = as.raw(c(0, 255, 16)),
          "x-n" = "12345678.9",
          "user-agent" = "app/1.0"
        ),
        deadline = d
      )
    }
    lapply(m$seen$requests, function(r) {
      list(r$url, r$headers, r$body, request_timeout(r))
    })
  }
  plain <- build()
  hostile <- local({
    withr::local_options(OutDec = ",", scipen = -5, digits = 3)
    withr::local_locale(c(LC_COLLATE = "C", LC_CTYPE = "C"))
    withr::local_timezone("Asia/Kolkata")
    build()
  })
  # The timeouts are measured from a clock, so compare all but those.
  strip <- function(x) lapply(x, `[`, 1:3)
  expect_identical(strip(hostile), strip(plain))
})
