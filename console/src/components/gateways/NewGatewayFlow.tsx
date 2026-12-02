"use client";

import { useRouter } from "next/navigation";
import { useMutation, useQuery } from "@tanstack/react-query";
import { errorText } from "@/lib/api/errors";
import { gatewaysCreateApiV1VirtualGatewaysPostMutation, mcpsListApiV1McpServersGetOptions, modelsListApiV1ModelsGetOptions } from "@/lib/api/generated/@tanstack/react-query.gen";
import { CreateFlow, type CreateValues, type FieldSpec } from "@/components/ui/CreateFlow";
import { LIMITS } from "@/lib/api/limits";
import type * as Api from "@/lib/api/generated";

type GatewayInput = Api.GatewayWrite;

/**
 * `/gateways/new` creation workflow. Model and MCP asset selections are
 * `multiselect` fields fed by the enabled catalog entries at mount (the API
 * bounds assets at 4096; disabled entries are never offered, so the server-side
 * existence gate can never reject the payload).
 */
export function NewGatewayFlow() {
  const router = useRouter();
  const back = () => router.replace("/gateways");

  const { data: models } = useQuery(modelsListApiV1ModelsGetOptions({ query: { page: 1, per_page: 100 } }));
  const { data: mcps } = useQuery(mcpsListApiV1McpServersGetOptions({ query: { page: 1, per_page: 100 } }));
  const createGateway = useMutation(gatewaysCreateApiV1VirtualGatewaysPostMutation());

  const enabledModels = (models?.data ?? []).filter((model) => model.active);
  const enabledMcps = (mcps?.data ?? []).filter((server) => server.active);

  const fields: FieldSpec[] = [
    {
      kind: "text",
      key: "name",
      label: "Name",
      hint: "1–256 bytes",
      maxLength: LIMITS.gatewayName,
      required: true,
    },
    {
      kind: "multiselect",
      key: "modelAssets",
      label: "Model assets",
      options: enabledModels.map((model) => ({ value: model.id, label: model.name })),
      mono: true,
    },
    {
      kind: "multiselect",
      key: "mcpAssets",
      label: "MCP assets",
      options: enabledMcps.map((server) => ({ value: server.id, label: server.name })),
      mono: true,
    },
  ];

  function buildInput(values: CreateValues): GatewayInput {
    return {
      name: values.name as string,
      active: true,
      model_ids: (values.modelAssets as string[] | undefined) ?? [],
      mcp_server_ids: (values.mcpAssets as string[] | undefined) ?? [],
    };
  }

  async function submit(input: GatewayInput) {
    try {
      await createGateway.mutateAsync({ body: input });
      return { ok: true as const };
    } catch (error) {
      return { ok: false as const, error: errorText(error, "create failed") };
    }
  }

  return (
    <CreateFlow
      title="New gateway"
      description="A virtual gateway is a named set of model and MCP assets; credentials are minted per gateway from its detail view."
      fields={fields}
      submitLabel="Create gateway"
      buildInput={buildInput}
      submit={submit}
      onDone={back}
      onCancel={back}
      parent={{ label: "Virtual Gateways", href: "/gateways" }}
    />
  );
}
