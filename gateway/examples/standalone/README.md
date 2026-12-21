# Standalone gateway

Run the Zig gateway alone, from one JSON file: no control plane, no
PostgreSQL, no console. The file uses the same schema (v3) as the runtime
snapshot the control plane serves, and it goes through the same validation,
compilation and immutable-generation swap. Only the source differs.

For a first trial without a provider key, use the
[local mock](../../../README.md#quick-start). This example connects to a
real provider. Use a disposable test key and expect provider charges.
The console, usage accounting, pricing and RBAC require a control plane.

## Run it

You need Docker (or a gateway binary built with `zig build`), Python 3, OpenSSL and curl. Run the commands from the repository root.

1. Copy the example and put your provider key in it. Keep the file private: it
   holds a provider secret in plain text. The local `standalone/` directory is
   ignored by Git; do not put your key in the tracked example.

   ```sh
   mkdir -p standalone
   cp gateway/examples/standalone/snapshot.json standalone/snapshot.json
   chmod 600 standalone/snapshot.json
   "${EDITOR:-vi}" standalone/snapshot.json      # set providers[0].config.api_key
   ```

2. Choose a signing secret and issue an API key for the credential declared in
   the file:

   ```sh
   export KOSMOY_GATEWAY_JWT_SECRET="$(openssl rand -hex 32)"
   KEY="$(scripts/gateway-key.py --snapshot standalone/snapshot.json --gateway local --subject local-key-1)"
   ```

3. Start the gateway. Mount the directory, not the file, so edits that replace
   the file (most editors, `mv`, config-map updates) reach the container. Run
   as your own user so the container can read the private file.

   ```sh
    docker build -f gateway/Dockerfile -t kosmoy-gateway .   # from the repository root
    docker run --rm -d --name kosmoy-standalone --user "$(id -u):$(id -g)" -p 127.0.0.1:8080:8080 \
     -e KOSMOY_GATEWAY_JWT_SECRET \
     -e KOSMOY_GATEWAY_RUNTIME_SNAPSHOT_FILE=/etc/kosmoy/snapshot.json \
     -v "$PWD/standalone:/etc/kosmoy:ro" \
     kosmoy-gateway
   ```

   Without Docker: `cd gateway && zig build -Doptimize=ReleaseFast`, then run
   `zig-out/bin/kosmoy-gateway` with the same two environment variables.

4. In the same terminal, which still holds `$KEY`, call it with plain HTTP:

   ```sh
    curl --retry 30 --retry-connrefused --retry-delay 1 http://127.0.0.1:8080/chat/completions \
     -H "Authorization: Bearer $KEY" -H 'content-type: application/json' \
     -d '{"model":"gpt-4o-mini","messages":[{"role":"user","content":"Say hello"}]}'
   ```

Stop the example with `docker stop kosmoy-standalone`. Run
`unset KEY KOSMOY_GATEWAY_JWT_SECRET` and revoke the test provider key
when you have finished. The local snapshot still contains the key.

## Change the configuration while it runs

The gateway checks the file once per second. To apply an edit, **raise
`revision`** and replace the file. The new configuration is validated and
compiled off the serving path, then swapped in atomically; requests in flight
finish on the generation they started with.

- An edit that does not raise `revision` is logged and ignored.
- A file that fails to parse or validate is logged and ignored; the last good
  configuration keeps serving. Read/parse/application failures are retried once
  per second so transient allocation failures can recover without another edit.
- To revoke a key, remove its credential from the gateway and raise
  `revision`. The key is rejected after successful synchronization, normally
  within about a second; check the logs for failures.

## The file

| Field | Meaning |
|---|---|
| `schema_version` | Always `3`. |
| `revision` | Positive integer; must increase for an edit to apply. |
| `providers[]` | Upstream accounts. `kind` is `openai`, `openai_compatible` or `anthropic_compatible` (config: `api_key`, `base_url`), or `azure_openai` (config: `api_key`, `resource_name`, `deployment`, `api_version`). |
| `models[]` | Public model names clients request. Each has 1 to 16 `remotes` (provider account, upstream model id, `position`), tried by ascending `position`, and an optional `evaluator` (`priority`, `quota_fallback` with `probe_after_seconds`, or `latency`). |
| `models[].remotes[].api_surface` | `openai_chat` for OpenAI-family providers, `anthropic_messages` for `anthropic_compatible`. `usage_dialect` and `pricing_calculator` must match it: `openai_chat.v1` (or `deepseek_chat.v1`, `openrouter_chat.v1`) and `anthropic_messages.v1`. |
| `mcp_servers[]` | Optional MCP Streamable HTTP upstreams: `id`, `name`, `upstream_url`, optional `header` line (`Name: value`) sent upstream. |
| `gateways[]` | Virtual gateways: the models and MCP servers they expose and their `credentials` (`id`, `token_subject`). An API key names a gateway `id` and a credential `token_subject`. |

Unknown fields are rejected. [`docs/architecture/runtime-state.md`](../../docs/architecture/runtime-state.md)
describes validation, and [`docs/reference/limits.md`](../../docs/reference/limits.md)
lists every bound.

## Usage reporting

Standalone mode publishes no usage: completed-request records are dropped at
admission and the shutdown summary counts them as `rejected_disabled`. To send
usage batches to a control plane anyway, set `KOSMOY_GATEWAY_USAGE_URL` and
`KOSMOY_GATEWAY_RUNTIME_SYNC_TOKEN`.
