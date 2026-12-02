"use client";

import { useRouter } from "next/navigation";
import { useMutation } from "@tanstack/react-query";
import { mcpsCreateApiV1McpServersPostMutation } from "@/lib/api/generated/@tanstack/react-query.gen";
import { errorText } from "@/lib/api/errors";
import { CreateFlow, type CreateValues, type FieldSpec } from "@/components/ui/CreateFlow";
import { LIMITS } from "@/lib/api/limits";
import type * as Api from "@/lib/api/generated";

type McpServerCreateInput = Api.McpWrite;

const FIELDS: FieldSpec[] = [
  {
    kind: "text",
    key: "name",
    label: "Name",
    hint: "1–256 bytes, URL path segment; / ? # rejected",
    maxLength: LIMITS.mcpName,
    required: true,
    mono: true,
  },
  {
    kind: "text",
    key: "upstreamUrl",
    label: "Upstream URL",
    hint: "absolute http(s) URL, no query/fragment/userinfo",
    maxLength: LIMITS.mcpUpstreamUrl,
    required: true,
    mono: true,
  },
  {
    kind: "password",
    key: "authHeader",
    label: "Auth header line",
    hint: "complete header line, e.g. authorization: Bearer <key> · write-only, never returned",
    maxLength: LIMITS.mcpAuthHeader,
    mono: true,
  },
  { kind: "checkbox", key: "enabled", label: "Enabled", defaultValue: true },
];

/**
 * `/mcp/new` creation workflow. The auth header is optional and write-only;
 * the control plane only ever reports a { kind, configured } descriptor.
 */
export function NewMcpFlow() {
  const router = useRouter();
  const createMcp = useMutation(mcpsCreateApiV1McpServersPostMutation());
  const back = () => router.replace("/mcp");

  function buildInput(values: CreateValues): McpServerCreateInput {
    const authHeader = values.authHeader as string;
    return {
      name: values.name as string,
      upstream_url: values.upstreamUrl as string,
      header: authHeader.trim() === "" ? null : authHeader,
      active: values.enabled === true,
    };
  }

  async function submit(input: McpServerCreateInput) {
    try {
      await createMcp.mutateAsync({ body: input });
      return { ok: true as const };
    } catch (error) {
      return { ok: false as const, error: errorText(error, "create failed") };
    }
  }

  return (
    <CreateFlow
      title="New MCP server"
      description="An MCP server is an upstream Model Context Protocol endpoint the runtime forwards tool calls to."
      fields={FIELDS}
      submitLabel="Create MCP server"
      buildInput={buildInput}
      submit={submit}
      onDone={back}
      onCancel={back}
      parent={{ label: "MCP", href: "/mcp" }}
    />
  );
}
