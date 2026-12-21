# Run the full stack locally

Use this path to explore how an administrator's configuration reaches the
gateway. For a first request without an external provider, start with the
[local mock](../README.md#quick-start). To run only the Zig process, use the
[standalone snapshot](../gateway/examples/standalone/README.md).

Use a trusted local machine with Git, Bash, Make, Python 3 and Docker Compose
v2. The gateway runs on Linux. Docker Desktop uses a Linux VM on macOS and
Windows. Keep the loopback binding and use disposable test credentials.
Read the [security policy](../SECURITY.md) before configuring a provider.

## Start and inspect

```sh
make up
```

The first run generates secrets in `.env`, builds missing images, starts
PostgreSQL and the three services below, and waits for health checks. Use
`make up-source` to rebuild from the checkout. Run `make info` to display
the local addresses and administrator password. Keep that output private.

| Service | Default address | First check |
| --- | --- | --- |
| Console | [127.0.0.1:3000](http://127.0.0.1:3000) | Sign in as `administrator` |
| Gateway | [127.0.0.1:8080/status](http://127.0.0.1:8080/status) | Inspect gateway status |
| Control plane | [127.0.0.1:8081/docs](http://127.0.0.1:8081/docs) | Browse the API |

## Follow one request

1. In the console, add a provider using a test key. Real providers can bill
   requests. Never use a production credential.
2. Create a public model and map it to an upstream deployment. Choose the
   API family your client uses.
3. Create a virtual gateway, bind the model and issue a gateway key. Save
   the key when it appears. The client uses this key to reach the gateway.
   The gateway uses the provider key upstream.
4. Allow the next successful snapshot refresh, normally about one second.
   Try one of the clients below with the gateway key in your local
   `KOSMOY_TEST_KEY` environment variable.

For OpenAI Chat Completions, install the OpenAI Python SDK and use
`client.chat.completions.create`. Set `KOSMOY_TEST_MODEL` to the public model
name you configured.

```python
import os
from openai import OpenAI

client = OpenAI(base_url="http://127.0.0.1:8080/v1", api_key=os.environ["KOSMOY_TEST_KEY"])
reply = client.chat.completions.create(
    model=os.environ["KOSMOY_TEST_MODEL"],
    messages=[{"role": "user", "content": "Reply with OK."}],
    max_tokens=16,
)
print(reply.choices[0].message.content)
```

For Anthropic Messages, use an Anthropic-compatible model and the Anthropic
Python SDK. The SDK appends `/v1/messages` to the base URL.

```python
import os
from anthropic import Anthropic

client = Anthropic(base_url="http://127.0.0.1:8080", auth_token=os.environ["KOSMOY_TEST_KEY"])
reply = client.messages.create(
    model=os.environ["KOSMOY_TEST_MODEL"],
    messages=[{"role": "user", "content": "Reply with OK."}],
    max_tokens=16,
)
print(reply.content)
```

Check usage in the console. Records are sent in the background and can be
lost under load. Revoke the test key in the virtual gateway when finished.
A revocation takes effect once the gateway successfully refreshes its snapshot.

## Configuration

`make env` (run by `make up`) creates `.env` for the Compose stack.

| Variable | Purpose |
|---|---|
| `KOSMOY_JWT_SECRET` | Signs console sessions. Only the control plane receives it (32+ bytes) |
| `KOSMOY_GATEWAY_KEY_SECRET` | The control plane signs gateway keys and the gateway verifies them with this secret. It must differ from `KOSMOY_JWT_SECRET`. Rotating it invalidates every API key (32+ bytes). `make env` adds it to an existing `.env` |
| `KOSMOY_ENCRYPTION_KEY` | Encrypts provider credentials at rest (32+ bytes) |
| `KOSMOY_RUNTIME_SYNC_TOKEN` | Authenticates the gateway to the control plane's internal endpoints |
| `KOSMOY_ADMIN_PASSWORD` | Initial `administrator` password, applied only when the account is created |
| `BIND_ADDRESS` | Interface for the published ports, default `127.0.0.1` |
| `CONSOLE_PORT`, `GATEWAY_PORT`, `CONTROL_PLANE_PORT` | Published ports |
| `MOCK_PROVIDER_PORT` | Published port of the mock provider while `make bench-mock` runs, default `18080` |
| `KOSMOY_BENCH_*` | Upstream choice, provider, mock delays and load shape for `make bench` and `make bench-mock`. See `.env.example` |

Gateway tuning (shard and worker counts, buffer bounds, timeouts) is documented
in [`gateway/.env.example`](../gateway/.env.example), control-plane settings in
[`config.py`](../control-plane/src/kosmoy_control_plane/config.py).

## Troubleshooting and shutdown

- If port 8080 is occupied, set `GATEWAY_PORT=8085` in your local `.env`
  and use that port in subsequent calls. The mock also needs port 18080.
- Use `make ps` to check health. A missing or invalid initial configuration
  prevents the gateway from opening its listener.
- The administrator password applies on first creation. Editing it in `.env`
  does not update an existing administrator. Keep the generated encryption
  key with your data.
- Run `make down` to stop the stack. It retains the database volume.
  `make clean` also deletes the volume and its data.

[Development and tests](../CONTRIBUTING.md) · [All environment settings](../.env.example)
