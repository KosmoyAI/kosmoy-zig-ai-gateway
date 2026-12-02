const impl = @import("runtime/catalog.zig");
const provider = @import("kosmoy-gateway-provider");

pub const ProviderType = impl.ProviderType;
pub const ProviderConfig = impl.ProviderConfig;
pub const ProviderAccount = impl.ProviderAccount;
pub const ServingProvider = impl.ServingProvider;
pub const WireFormat = impl.WireFormat;
pub const ClientProtocol = impl.ClientProtocol;
pub const UpstreamProtocol = impl.UpstreamProtocol;
pub const validateCompatibility = impl.validateCompatibility;
pub const upstreamProtocolOf = impl.upstreamProtocolOf;
pub const upstreamProtocolOfClient = impl.upstreamProtocolOfClient;
pub const ProviderCacheId = impl.ProviderCacheId;
pub const buildAccount = provider.buildAccount;
pub const max_model_name_bytes = impl.max_model_name_bytes;
pub const max_provider_accounts = impl.max_provider_accounts;
pub const max_mcp_servers = impl.max_mcp_servers;
pub const max_mcp_name_bytes = impl.max_mcp_name_bytes;
pub const max_mcp_auth_line_bytes = impl.max_mcp_auth_line_bytes;
pub const isValidHeaderLineGrammar = impl.isValidHeaderLineGrammar;
pub const max_model_remotes = impl.max_model_remotes;
pub const max_total_model_remotes = impl.max_total_model_remotes;
pub const max_model_remote_position = impl.max_model_remote_position;
pub const ModelStatus = impl.ModelStatus;
pub const ModelStatusRegistry = impl.ModelStatusRegistry;
pub const ModelEvaluator = impl.ModelEvaluator;
pub const ModelRemoteRoute = impl.ModelRemoteRoute;
pub const CompiledModelRemote = impl.CompiledModelRemote;
pub const ModelRoute = impl.ModelRoute;
pub const CompiledModel = impl.CompiledModel;
pub const RemoteSelection = impl.RemoteSelection;
pub const McpRoute = impl.McpRoute;
pub const CompiledMcp = impl.CompiledMcp;
pub const ModelTarget = impl.ModelTarget;
pub const McpTarget = impl.McpTarget;
pub const CompiledUpstreamTarget = impl.CompiledUpstreamTarget;
pub const CatalogBuilder = impl.CatalogBuilder;
pub const Catalog = impl.Catalog;
pub const initFixture = impl.initFixture;

test {
    _ = impl;
}
