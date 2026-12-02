from kosmoy_control_plane.runtime.notifications import RuntimeNotifications


def test_runtime_notifications_normalizes_sqlalchemy_ssl_parameter() -> None:
    notifications = RuntimeNotifications(
        "postgresql+asyncpg://user:password@database:5432/kosmoy?ssl=disable"
    )

    assert notifications._database_url == (
        "postgresql://user:password@database:5432/kosmoy?sslmode=disable"
    )
