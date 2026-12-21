from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path
from types import ModuleType
from unittest.mock import call, patch


def load_migration(name: str) -> ModuleType:
    path = Path(__file__).parents[1] / "alembic" / "versions" / name
    spec = spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    module = module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def test_time_of_use_price_constraints_and_downgrade() -> None:
    migration = load_migration("0006_time_of_use_model_pricing.py")

    with patch.object(migration, "op") as operations:
        migration.upgrade()

    assert operations.create_check_constraint.call_args_list == [
        call(
            "ck_model_prices_schedule_complete",
            "model_prices",
            """
        (schedule_timezone IS NULL AND peak_windows IS NULL
         AND peak_input_price_per_million IS NULL
         AND peak_output_price_per_million IS NULL
         AND peak_cache_price_per_million IS NULL)
        OR
        (schedule_timezone IS NOT NULL AND peak_windows IS NOT NULL
         AND peak_input_price_per_million IS NOT NULL
         AND peak_output_price_per_million IS NOT NULL)
        """,
        ),
        call(
            "ck_model_prices_peak_input_price_nonnegative",
            "model_prices",
            "peak_input_price_per_million >= 0",
        ),
        call(
            "ck_model_prices_peak_output_price_nonnegative",
            "model_prices",
            "peak_output_price_per_million >= 0",
        ),
        call(
            "ck_model_prices_peak_cache_price_nonnegative",
            "model_prices",
            "peak_cache_price_per_million >= 0",
        ),
    ]

    with patch.object(migration, "op") as operations:
        migration.downgrade()

    assert operations.drop_constraint.call_args_list == [
        call("ck_model_prices_peak_cache_price_nonnegative", "model_prices", type_="check"),
        call("ck_model_prices_peak_output_price_nonnegative", "model_prices", type_="check"),
        call("ck_model_prices_peak_input_price_nonnegative", "model_prices", type_="check"),
        call("ck_model_prices_schedule_complete", "model_prices", type_="check"),
    ]
