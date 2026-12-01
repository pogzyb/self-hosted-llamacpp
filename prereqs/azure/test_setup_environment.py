import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import unittest
from unittest.mock import patch


spec = importlib.util.spec_from_file_location(
    "setup_environment", Path(__file__).with_name("setup_environment.py")
)
setup = importlib.util.module_from_spec(spec)
spec.loader.exec_module(setup)

ACCOUNT = {"name": "Test", "id": "subscription", "user": {"type": "user"}}
VAULT_ID = (
    "/subscriptions/test/resourceGroups/rg/providers/Microsoft.KeyVault/vaults/vault"
)


class SetupEnvironmentTests(unittest.TestCase):
    def run_setup(
        self, existing=False, secrets=None, values=("client-value", "backend-value")
    ):
        calls = []
        secret_paths = []
        secrets = secrets or []

        def run(command, **kwargs):
            calls.append(command)
            operation = command[1:4]
            if command[1:3] == ["account", "show"]:
                output = json.dumps(ACCOUNT)
            elif command[1:3] == ["group", "exists"]:
                output = "true" if existing else "false"
            elif operation == ["containerapp", "env", "list"]:
                output = json.dumps([{"name": "custom-env"}] if existing else [])
            elif operation == ["containerapp", "env", "show"]:
                output = json.dumps(
                    {
                        "properties": {
                            "workloadProfiles": [
                                {
                                    "name": "Consumption",
                                    "workloadProfileType": "Consumption",
                                }
                            ]
                        }
                    }
                )
            elif command[1:3] == ["keyvault", "list"]:
                output = json.dumps([{"name": "custom-vault"}] if existing else [])
            elif command[1:3] == ["keyvault", "show"]:
                output = json.dumps({"id": VAULT_ID})
            elif operation == ["keyvault", "secret", "list"]:
                output = json.dumps(secrets)
            elif operation == ["keyvault", "secret", "set"]:
                path = command[command.index("--file") + 1]
                secret_paths.append(path)
                self.assertEqual(os.stat(path).st_mode & 0o077, 0)
                self.assertNotIn(Path(path).read_text(), command)
                name = command[command.index("--name") + 1]
                output = f"https://vault.vault.azure.net/secrets/{name}/version"
            else:
                output = ""
            return subprocess.CompletedProcess(command, 0, stdout=output)

        inputs = [
            "custom-rg",
            "westus3",
            "custom-env",
            "custom-vault",
            "client-key",
            "backend-key",
        ]
        output = io.StringIO()
        with (
            patch("builtins.input", side_effect=inputs),
            patch.object(setup.getpass, "getpass", side_effect=values),
            patch.object(setup.subprocess, "run", side_effect=run),
            contextlib.redirect_stdout(output),
        ):
            setup.main()
        self.assertTrue(all(not os.path.exists(path) for path in secret_paths))
        return calls, output.getvalue()

    def test_creates_resources_and_prints_terraform_inputs(self):
        calls, output = self.run_setup()
        environment = next(
            c for c in calls if c[1:4] == ["containerapp", "env", "create"]
        )
        self.assertIn("--enable-workload-profiles", environment)
        self.assertIn('resource_group_name = "custom-rg"', output)
        self.assertIn('container_app_environment_name = "custom-env"', output)
        self.assertIn(
            'proxy_api_key_secret_url = "https://vault.vault.azure.net/secrets/client-key/version"',
            output,
        )
        self.assertIn(
            'llamacpp_api_key_secret_url = "https://vault.vault.azure.net/secrets/backend-key/version"',
            output,
        )
        self.assertNotIn("client-value", output)

    def test_reuses_existing_resources_and_secrets_without_writing(self):
        secrets = [
            {
                "id": "https://vault.vault.azure.net/secrets/CLIENT-KEY",
                "attributes": {"enabled": True},
            },
            {
                "id": "https://vault.vault.azure.net/secrets/backend-key",
                "attributes": {"enabled": True},
            },
        ]
        calls, output = self.run_setup(existing=True, secrets=secrets, values=())
        list_command = next(
            c for c in calls if c[1:4] == ["keyvault", "secret", "list"]
        )
        self.assertIn("--include-managed", list_command)
        self.assertFalse(any(c[1:3] == ["group", "create"] for c in calls))
        self.assertFalse(
            any(
                c[1:4]
                in (["containerapp", "env", "create"], ["keyvault", "secret", "set"])
                for c in calls
            )
        )
        self.assertFalse(any(c[1:3] == ["keyvault", "create"] for c in calls))
        self.assertIn(
            'proxy_api_key_secret_url = "https://vault.vault.azure.net/secrets/CLIENT-KEY"',
            output,
        )
        self.assertIn("already exists; using it without changing its value", output)

    def test_partial_retry_preserves_existing_secret(self):
        secrets = [
            {
                "id": "https://vault.vault.azure.net/secrets/client-key",
                "attributes": {"enabled": True},
            }
        ]
        calls, _ = self.run_setup(
            existing=True, secrets=secrets, values=("new-backend",)
        )
        sets = [c for c in calls if c[1:4] == ["keyvault", "secret", "set"]]
        self.assertEqual(len(sets), 1)
        self.assertEqual(sets[0][sets[0].index("--name") + 1], "backend-key")

    def test_rbac_denial_offers_vault_scoped_role_and_retries(self):
        oid = "11111111-2222-3333-4444-555555555555"
        denied = subprocess.CalledProcessError(
            1, "az", stderr=f"ForbiddenByRbac Caller: oid={oid};"
        )
        operation = unittest.mock.Mock(side_effect=[denied, denied, "success"])
        with (
            patch("builtins.input", return_value="y"),
            patch.object(setup, "az") as az,
            patch.object(setup.time, "sleep"),
        ):
            self.assertEqual(
                setup.secret_operation(operation, VAULT_ID, ACCOUNT), "success"
            )
        command = az.call_args.args
        self.assertEqual(command[command.index("--scope") + 1], VAULT_ID)
        self.assertEqual(command[command.index("--assignee-object-id") + 1], oid)
        self.assertEqual(operation.call_count, 3)

    def test_non_rbac_error_does_not_assign_role(self):
        denied = subprocess.CalledProcessError(1, "az", stderr="ForbiddenByFirewall")
        with patch.object(setup, "az") as az:
            with self.assertRaises(subprocess.CalledProcessError):
                setup.secret_operation(
                    unittest.mock.Mock(side_effect=denied), VAULT_ID, ACCOUNT
                )
        az.assert_not_called()

    def test_declined_role_assignment_fails_with_guidance(self):
        denied = subprocess.CalledProcessError(1, "az", stderr="ForbiddenByRbac")
        with patch("builtins.input", return_value="n"), patch.object(setup, "az") as az:
            with self.assertRaisesRegex(ValueError, "Grant the signed-in identity"):
                setup.secret_operation(
                    unittest.mock.Mock(side_effect=denied), VAULT_ID, ACCOUNT
                )
        az.assert_not_called()

    def test_role_assignment_timeout_is_reported(self):
        denied = subprocess.CalledProcessError(
            1,
            "az",
            stderr="ForbiddenByRbac Caller: oid=11111111-2222-3333-4444-555555555555;",
        )
        with (
            patch("builtins.input", return_value="y"),
            patch.object(setup, "az"),
            patch.object(setup.time, "monotonic", side_effect=[0, 120]),
        ):
            with self.assertRaisesRegex(ValueError, "still denied"):
                setup.secret_operation(
                    unittest.mock.Mock(side_effect=denied), VAULT_ID, ACCOUNT
                )

    def test_equal_new_keys_are_rejected(self):
        with self.assertRaisesRegex(ValueError, "key values must be different"):
            self.run_setup(values=("same", "same"))

    def test_disabled_existing_secret_is_rejected(self):
        secrets = [
            {
                "id": "https://vault.vault.azure.net/secrets/client-key",
                "attributes": {"enabled": False},
            }
        ]
        with self.assertRaisesRegex(ValueError, "disabled"):
            self.run_setup(existing=True, secrets=secrets, values=())

    def test_incompatible_environment_is_not_modified(self):
        results = [
            json.dumps(ACCOUNT),
            "true",
            '[{"name":"env"}]',
            '{"properties": {"workloadProfiles": []}}',
        ]
        with (
            patch.object(setup, "az", side_effect=results) as az,
            patch(
                "builtins.input",
                side_effect=["rg", "westus3", "env", "vault", "client", "backend"],
            ),
        ):
            with self.assertRaisesRegex(ValueError, "Consumption workload profile"):
                setup.main()
        self.assertEqual(az.call_count, 4)

    def test_rejects_duplicate_secret_names(self):
        with (
            patch.object(setup, "az", return_value=json.dumps(ACCOUNT)) as az,
            patch(
                "builtins.input",
                side_effect=["rg", "westus3", "env", "vault", "Key", "key"],
            ),
        ):
            with self.assertRaisesRegex(ValueError, "secret names must be different"):
                setup.main()
        self.assertEqual(az.call_count, 1)

    def test_removes_secret_file_if_azure_cli_fails(self):
        paths = []

        def fail(*args):
            path = args[args.index("--file") + 1]
            paths.append(path)
            self.assertEqual(Path(path).read_text(), "private-value")
            raise subprocess.CalledProcessError(1, "az")

        with patch.object(setup, "az", side_effect=fail):
            with self.assertRaises(subprocess.CalledProcessError):
                setup.set_secret("vault", "secret", "private-value")
        self.assertFalse(os.path.exists(paths[0]))


if __name__ == "__main__":
    unittest.main()
