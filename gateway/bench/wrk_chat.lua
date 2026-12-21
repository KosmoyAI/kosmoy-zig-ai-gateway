-- Every column pays for the same response checks. Semantic JSON/SSE checks run
-- separately before and after load; these inexpensive checks cover every response.
local threads = {}
local stream = os.getenv("BENCH_STREAM") == "true"
wrk.method = "POST"
wrk.body = assert(os.getenv("BENCH_BODY"), "BENCH_BODY is required")
wrk.headers["Content-Type"] = "application/json"
wrk.headers["Authorization"] = "Bearer " .. assert(os.getenv("BENCH_API_KEY"))

function setup(thread)
  table.insert(threads, thread)
end

function init()
  responses, http_errors, protocol_errors = 0, 0, 0
end

function response(status, headers, body)
  responses = responses + 1
  if status ~= 200 then
    http_errors = http_errors + 1
    return
  end
  local content_type = ""
  for name, value in pairs(headers) do
    if name:lower() == "content-type" then content_type = value end
  end
  local valid
  if stream then
    valid = content_type:match("^text/event%-stream")
      and body:match("data:%s*%[DONE%]%s*$")
      and body:match('"finish_reason"%s*:%s*"[%a_]+"')
  else
    valid = content_type:match("^application/json")
      and body:match('^%s*{') and body:match('}%s*$')
      and body:match('"choices"%s*:') and body:match('"content"%s*:')
      and not body:match('"error"%s*:')
  end
  if not valid then protocol_errors = protocol_errors + 1 end
end

function done(summary, latency)
  local count, http, protocol = 0, 0, 0
  for _, thread in ipairs(threads) do
    count = count + thread:get("responses")
    http = http + thread:get("http_errors")
    protocol = protocol + thread:get("protocol_errors")
  end
  io.write(string.format("Bench validation: responses %d, http %d, protocol %d\n", count, http, protocol))
  io.write(string.format("  95%% %.3fus\n", latency:percentile(95)))
  io.write("Latency percentile grid (percent,us):\n")
  for p = 1, 99 do io.write(string.format("%d,%.3f\n", p, latency:percentile(p))) end
  io.write(string.format("99.9,%.3f\n", latency:percentile(99.9)))
end
