# Fail when MainActor.assumeIsolated uses self without its own capture list.
# Swift 5.10 treats self inside a nested closure as a strong capture, even when
# the outer closure is [weak self], and rejects the build. Bind weak self to a
# local before the call, or put [weak self] on the assumeIsolated closure
# itself (commit bcb6110).
# Usage: awk -f check-assume-isolated.awk -v path=FILE FILE

function starts(text, i, s) {
  return substr(text, i, length(s)) == s
}

function is_ident(c) {
  return c ~ /[A-Za-z0-9_]/
}

function skip_string(text, i,    quote, n, c) {
  quote = substr(text, i, 1)
  i++
  n = length(text)
  while (i <= n) {
    c = substr(text, i, 1)
    if (c == "\\") {
      i += 2
      continue
    }
    if (c == quote) return i + 1
    i++
  }
  return n + 1
}

function skip_ws_comments(text, i,    n, c, nl, rest, end) {
  n = length(text)
  while (i <= n) {
    if (starts(text, i, "//")) {
      nl = index(substr(text, i), "\n")
      if (nl == 0) return n + 1
      i += nl
      continue
    }
    if (starts(text, i, "/*")) {
      rest = substr(text, i + 2)
      end = index(rest, "*/")
      if (end == 0) return n + 1
      i = i + end + 3
      continue
    }
    c = substr(text, i, 1)
    if (c == " " || c == "\t" || c == "\r" || c == "\n") {
      i++
      continue
    }
    break
  }
  return i
}

function matching_bracket(text, open_at, open_ch, close_ch,    depth, i, n, c, nl, rest, end) {
  depth = 0
  i = open_at
  n = length(text)
  while (i <= n) {
    if (starts(text, i, "//")) {
      nl = index(substr(text, i), "\n")
      if (nl == 0) return n + 1
      i += nl
      continue
    }
    if (starts(text, i, "/*")) {
      rest = substr(text, i + 2)
      end = index(rest, "*/")
      if (end == 0) return n + 1
      i = i + end + 3
      continue
    }
    c = substr(text, i, 1)
    if (c == "\"" || c == "'") {
      i = skip_string(text, i)
      continue
    }
    if (c == open_ch) depth++
    else if (c == close_ch) {
      depth--
      if (depth == 0) return i + 1
    }
    i++
  }
  return n + 1
}

function body_uses_self(body,    i, n, nl, rest, end, before, after) {
  i = 1
  n = length(body)
  while (i <= n) {
    if (starts(body, i, "//")) {
      nl = index(substr(body, i), "\n")
      if (nl == 0) return 0
      i += nl
      continue
    }
    if (starts(body, i, "/*")) {
      rest = substr(body, i + 2)
      end = index(rest, "*/")
      if (end == 0) return 0
      i = i + end + 3
      continue
    }
    c = substr(body, i, 1)
    if (c == "\"" || c == "'") {
      i = skip_string(body, i)
      continue
    }
    if (starts(body, i, "self")) {
      before = (i == 1) ? "" : substr(body, i - 1, 1)
      after = (i + 4 <= n) ? substr(body, i + 4, 1) : ""
      if (before != "." && !is_ident(before) && !is_ident(after)) return i
    }
    i++
  }
  return 0
}

function line_at(text, pos,    s, n) {
  if (pos < 1) pos = 1
  s = substr(text, 1, pos - 1)
  n = gsub(/\n/, "\n", s)
  return n + 1
}

function find_from(text, s, start,    rest, at) {
  if (start < 1) start = 1
  if (start > length(text)) return 0
  rest = substr(text, start)
  at = index(rest, s)
  if (at == 0) return 0
  return start + at - 1
}

function scan(text, path,    needle, nlen, start, at, before, parsed, i, open_brace, has_capture, after_capture, in_at, body_start, body_end, body, hit, line, nextch) {
  needle = "MainActor.assumeIsolated"
  nlen = length(needle)
  start = 1
  while (1) {
    at = find_from(text, needle, start)
    if (at == 0) break
    before = (at == 1) ? "" : substr(text, at - 1, 1)
    if (is_ident(before)) {
      start = at + nlen
      continue
    }
    i = skip_ws_comments(text, at + nlen)
    if (i > length(text) || substr(text, i, 1) != "{") {
      start = at + nlen
      continue
    }
    open_brace = i
    i = skip_ws_comments(text, i + 1)
    has_capture = (i <= length(text) && substr(text, i, 1) == "[")
    if (has_capture) {
      after_capture = matching_bracket(text, i, "[", "]")
      in_at = skip_ws_comments(text, after_capture)
      if (starts(text, in_at, "in")) {
        nextch = (in_at + 2 <= length(text)) ? substr(text, in_at + 2, 1) : ""
        if (!is_ident(nextch)) body_start = skip_ws_comments(text, in_at + 2)
        else body_start = after_capture
      } else {
        body_start = after_capture
      }
    } else {
      body_start = i
    }
    body_end = matching_bracket(text, open_brace, "{", "}") - 1
    if (body_end < body_start) body_end = body_start
    if (!has_capture) {
      body = substr(text, body_start, body_end - body_start + 1)
      hit = body_uses_self(body)
      if (hit > 0) {
        line = line_at(text, body_start + hit - 1)
        printf "check-assume-isolated: %s:%d: MainActor.assumeIsolated uses self without its own capture list.\n", path, line > "/dev/stderr"
        printf "check-assume-isolated: Bind [weak self] to a local before MainActor.assumeIsolated, or put [weak self] on that closure. A nested closure captures self strongly, and Swift 5.10 rejects that (bcb6110).\n" > "/dev/stderr"
        errors++
      }
    }
    start = at + nlen
  }
}

BEGIN {
  errors = 0
  text = ""
  while ((getline line < ARGV[1]) > 0) text = text line "\n"
  close(ARGV[1])
  if (path == "") path = ARGV[1]
  scan(text, path)
  exit (errors > 0 ? 1 : 0)
}
