from fastapi import APIRouter

from kosmoy_control_plane.api import (
    gateways,
    groups,
    mcp,
    models,
    pricing_policies,
    providers,
    roles,
    runtime,
    usage,
    users,
)

router = APIRouter()

router.include_router(users.router)
router.include_router(roles.router)
router.include_router(groups.router)
router.include_router(providers.router)
router.include_router(models.router)
router.include_router(mcp.router)
router.include_router(gateways.router)
router.include_router(runtime.router)
router.include_router(usage.router)
router.include_router(pricing_policies.router)
