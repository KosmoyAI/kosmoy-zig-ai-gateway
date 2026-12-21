import { defineConfig } from "@hey-api/openapi-ts";

export default defineConfig({
  input: "./openapi/control-plane.json",
  output: {
    path: "src/lib/api/generated",
  },
  plugins: [
    "@hey-api/typescript",
    "@hey-api/sdk",
    {
      name: "@tanstack/react-query",
      queryOptions: true,
      mutationOptions: true,
    },
  ],
});
