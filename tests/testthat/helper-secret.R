# The token the credentials tests send. Built at run time, because a closure
# defined under testthat keeps its source file, and a literal written there
# would be found in every object that holds such a closure.
test_secret <- function() {
  paste(rev(strsplit("NEKOT-TERCES", "", fixed = TRUE)[[1L]]), collapse = "")
}

# Whether `secret` occurs in the bytes serialize() writes for `x`: what
# saveRDS(), callr, future, mirai and parallel would carry (#56).
has_secret <- function(x, secret = test_secret()) {
  # Under load_all(), serialize() warns that package:zugrpc may not be
  # available when loading; the bytes are what this checks.
  bytes <- suppressWarnings(serialize(x, NULL))
  length(grepRaw(secret, bytes, fixed = TRUE)) > 0L
}

# mock_channel() keeps the requests it saw in its transport, which the
# channel's client holds, so has_secret() on such a channel would find the
# test's own record. This one keeps each sent header value reversed, which
# is still exact evidence of what was sent; sent_secret() reads it back.
secret_channel <- function(respond, ...) {
  seen <- new.env(parent = emptyenv())
  seen$headers <- list()
  fake <- zuhttp::zu_mock_transport(function(req) {
    h <- req$headers
    h[] <- vapply(h, function(v) intToUtf8(rev(utf8ToInt(v))), "")
    seen$headers <- c(seen$headers, list(h))
    respond(req)
  })
  ch <- grpc_channel(
    "http://localhost:50051",
    client = zuhttp::zu_client(transport = fake),
    ...
  )
  list(channel = ch, seen = seen)
}

sent_secret <- function(m, i, name) {
  h <- m$seen$headers[[i]]
  v <- unname(h[tolower(names(h)) == name])
  intToUtf8(rev(utf8ToInt(v)))
}
