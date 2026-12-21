# Closed-loop benchmark results

Whole-response latency, not fixed-rate tail latency or percentiles of gateway overhead.
RPS and latency are medians of per-round values; ranges show individual rounds.

| File / column | Rounds | RPS median (min–max) | p50 ms | p95 ms | p99 ms (min–max) |
| --- | ---: | ---: | ---: | ---: | ---: |
| 20261026T092407Z-13e3124.json / direct | 5 | 25841.12 (21543.48–51501.43) | 0.380 | 2.635 | 5.210 (2.080–5.400) |
| 20261026T092407Z-13e3124.json / gateway | 5 | 10247.35 (8703.58–11220.90) | 0.980 | 4.858 | 7.110 (6.160–9.460) |
| 20261026T092407Z-13e3124.json / litellm | 5 | 183.77 (166.47–199.22) | 51.190 | 228.174 | 279.160 (275.080–285.530) |
| 20261026T092407Z-13e3124.json / litellm-rust | 5 | 7899.68 (6163.17–8791.95) | 1.090 | 5.732 | 9.160 (7.180–14.520) |
| 20261026T092407Z-13e3124.json / bifrost | 5 | 2956.79 (2868.09–3264.78) | 3.890 | 20.900 | 34.160 (32.640–35.120) |
| 20261026T102046Z-13e3124.json / direct | 5 | 5798.82 (5503.67–10806.02) | 2.010 | 9.798 | 15.260 (8.810–17.340) |
| 20261026T102046Z-13e3124.json / gateway | 5 | 4707.89 (4453.00–6050.52) | 2.470 | 12.401 | 18.650 (16.360–20.220) |
| 20261026T102046Z-13e3124.json / litellm | 5 | 200.93 (176.49–258.71) | 50.710 | 216.940 | 258.940 (225.530–287.980) |
| 20261026T102046Z-13e3124.json / litellm-rust | 5 | 4709.51 (4000.15–6044.95) | 2.460 | 12.288 | 18.390 (15.130–20.430) |
| 20261026T102046Z-13e3124.json / bifrost | 5 | 2189.08 (1898.12–2803.12) | 5.440 | 27.870 | 40.940 (35.200–44.340) |

**Official LiteLLM Rust compatibility exception:** buffered responses may omit object/id metadata; content, model and token usage are checked. Streaming is unsupported at the pinned revision. These figures do not establish OpenAI protocol compatibility.
