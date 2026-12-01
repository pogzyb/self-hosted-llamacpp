#!/usr/bin/env python3
"""Create the existing Azure resources required by the Terraform deployment."""

import getpass
import json
import os
import re
import subprocess
import sys
import tempfile
import time


def az(*args):
    result = subprocess.run(
        ["az", *args, "--only-show-errors"],
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    return result.stdout.strip()


def prompt(label, default=None):
    while True:
        suffix = f" [{default}]" if default else ""
        value = input(f"{label}{suffix}: ").strip()
        if value or default:
            return value or default
        print("A value is required.")


def prompt_secret(label):
    while True:
        value = getpass.getpass(f"{label}: ")
        if value:
            return value
        print("A nonempty key is required.")


def set_secret(vault, name, value):
    # Azure CLI reads a private temporary file instead of exposing the key in argv.
    path = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w", encoding="utf-8", delete=False
        ) as secret_file:
            path = secret_file.name
            secret_file.write(value)
        secret_url = az(
            "keyvault",
            "secret",
            "set",
            "--vault-name",
            vault,
            "--name",
            name,
            "--file",
            path,
            "--encoding",
            "utf-8",
            "--query",
            "id",
            "-o",
            "tsv",
        )
        if not secret_url.startswith("https://"):
            raise ValueError(f"Azure CLI did not return a valid secret URL for {name}.")
        return secret_url
    finally:
        if path is not None:
            os.unlink(path)


def secret_operation(operation, vault_id, account):
    try:
        return operation()
    except subprocess.CalledProcessError as error:
        if "ForbiddenByRbac" not in (error.stderr or ""):
            raise
        print(
            "Key Vault denied secret access: the signed-in identity lacks a data-plane role."
        )
        if input(
            "Grant it Key Vault Secrets Officer on this vault? [y/N]: "
        ).strip().lower() not in ("y", "yes"):
            raise ValueError(
                "Grant the signed-in identity Key Vault Secrets Officer on the vault, "
                "wait for propagation, and rerun setup."
            ) from error
        match = re.search(r"\boid=([0-9a-fA-F-]{36})\b", error.stderr)
        principal_id = (
            match.group(1) if match else prompt("Signed-in identity object ID")
        )
        if not re.fullmatch(
            r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}", principal_id
        ):
            raise ValueError("The identity object ID must be a UUID.")
        principal_type = {"user": "User", "servicePrincipal": "ServicePrincipal"}.get(
            account["user"]["type"]
        )
        if not principal_type:
            raise ValueError(
                "Unsupported Azure CLI identity type for automatic role assignment."
            )
        try:
            az(
                "role",
                "assignment",
                "create",
                "--assignee-object-id",
                principal_id,
                "--assignee-principal-type",
                principal_type,
                "--role",
                "Key Vault Secrets Officer",
                "--scope",
                vault_id,
                "-o",
                "none",
            )
        except subprocess.CalledProcessError as assignment_error:
            if "RoleAssignmentExists" not in (assignment_error.stderr or ""):
                raise
            print("The role assignment already exists; waiting for propagation.")
        print(
            "Waiting up to two minutes for Key Vault permissions to propagate...",
            flush=True,
        )
        deadline = time.monotonic() + 120
        while True:
            try:
                return operation()
            except subprocess.CalledProcessError as retry_error:
                if "ForbiddenByRbac" not in (retry_error.stderr or ""):
                    raise
                if time.monotonic() >= deadline:
                    raise ValueError(
                        "Key Vault access is still denied. Check role assignments, deny assignments "
                        "and propagation, then rerun setup."
                    ) from retry_error
                time.sleep(5)


def main():
    account = json.loads(az("account", "show", "-o", "json"))
    print(f"Using subscription: {account['name']} ({account['id']})")
    print(
        "Select another subscription with 'az account set' before running this script."
    )
    group = prompt("Resource group name", "rg-selfhostedllamacpp")
    location = prompt("Azure region (must support the required GPU workload)")
    environment = prompt("Container Apps environment name", "selfhostedllamacpp")
    vault = prompt("Key Vault name (globally unique if creating a new vault)")
    proxy_name = prompt("Key Vault secret name for API_KEY", "proxy-api-key")
    llama_name = prompt(
        "Key Vault secret name for LLAMACPP_API_KEY", "llamacpp-api-key"
    )
    if not all(
        re.fullmatch(r"[a-zA-Z0-9-]+", name) for name in (proxy_name, llama_name)
    ):
        raise ValueError("Secret names may contain only letters, numbers, and hyphens.")
    if proxy_name.lower() == llama_name.lower():
        raise ValueError("The two Key Vault secret names must be different.")
    if az("group", "exists", "--name", group, "-o", "tsv") == "true":
        print("Resource group already exists; using it.")
    else:
        print("Creating resource group...", flush=True)
        az("group", "create", "--name", group, "--location", location, "-o", "none")

    environments = json.loads(
        az("containerapp", "env", "list", "-g", group, "-o", "json")
    )
    existing_environment = next(
        (item for item in environments if item["name"].lower() == environment.lower()),
        None,
    )
    if existing_environment:
        details = json.loads(
            az(
                "containerapp",
                "env",
                "show",
                "-g",
                group,
                "-n",
                environment,
                "-o",
                "json",
            )
        )
        profiles = details.get("properties", {}).get("workloadProfiles") or []
        if not any(
            p["name"].lower() == "consumption"
            and p["workloadProfileType"].lower() == "consumption"
            for p in profiles
        ):
            raise ValueError(
                "The existing environment must have a Consumption workload profile for Terraform."
            )
        print("Container Apps environment already exists; using it.")
    else:
        print("Creating workload-profile Container Apps environment...", flush=True)
        az(
            "containerapp",
            "env",
            "create",
            "--name",
            environment,
            "--resource-group",
            group,
            "--location",
            location,
            "--enable-workload-profiles",
            "true",
            "-o",
            "none",
        )

    vaults = json.loads(az("keyvault", "list", "-o", "json"))
    if any(item["name"].lower() == vault.lower() for item in vaults):
        print("Key Vault already exists; using it.")
    else:
        print("Creating RBAC-enabled Key Vault...", flush=True)
        az(
            "keyvault",
            "create",
            "--name",
            vault,
            "--resource-group",
            group,
            "--location",
            location,
            "--enable-rbac-authorization",
            "true",
            "-o",
            "none",
        )
    vault_info = json.loads(az("keyvault", "show", "--name", vault, "-o", "json"))
    if vault_info.get("properties", {}).get("enableRbacAuthorization") is False:
        print(
            "Existing vault uses access policies; app identities will need secret get policies."
        )

    secrets = json.loads(
        secret_operation(
            lambda: az(
                "keyvault",
                "secret",
                "list",
                "--vault-name",
                vault,
                "--include-managed",
                "true",
                "-o",
                "json",
            ),
            vault_info["id"],
            account,
        )
    )
    existing_secrets = {
        item["id"].rstrip("/").rsplit("/", 1)[-1].lower(): item for item in secrets
    }
    urls = {}
    missing = []
    for name, label in (
        (proxy_name, "API_KEY (proxy client key)"),
        (llama_name, "LLAMACPP_API_KEY (backend key)"),
    ):
        item = existing_secrets.get(name.lower())
        if item:
            if not item.get("attributes", {}).get("enabled", True):
                raise ValueError(f"Existing secret {name} is disabled.")
            print(
                f"Key Vault secret {name} already exists; using it without changing its value."
            )
            urls[name] = item["id"]
        else:
            missing.append((name, label))
    if existing_secrets and len(missing) < 2:
        print("Ensure the existing proxy and backend key values are different.")
    values = {name: prompt_secret(label) for name, label in missing}
    if len(values) == 2 and values[proxy_name] == values[llama_name]:
        raise ValueError("The proxy and backend key values must be different.")
    for name, _ in missing:
        print(f"Creating Key Vault secret {name}...", flush=True)
        urls[name] = secret_operation(
            lambda name=name: set_secret(vault, name, values[name]),
            vault_info["id"],
            account,
        )
    proxy_url = urls[proxy_name]
    llama_url = urls[llama_name]
    print("\nAdd these values to your Terraform variables file:")
    print(f"resource_group_name = {json.dumps(group)}")
    print(f"container_app_environment_name = {json.dumps(environment)}")
    print(f"proxy_api_key_secret_url = {json.dumps(proxy_url)}")
    print(f"llamacpp_api_key_secret_url = {json.dumps(llama_url)}")
    print(
        "\nGrant the Terraform-created identities access to the secrets before deploying the apps."
    )
    print("See the Azure deployment instructions in README.md.")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, OSError) as error:
        print(f"Setup failed: {error}", file=sys.stderr)
        print("Any resources already created remain in Azure.", file=sys.stderr)
        sys.exit(1)
    except subprocess.CalledProcessError as error:
        if error.stderr:
            print(error.stderr.rstrip(), file=sys.stderr)
        print(
            f"Setup failed: Azure CLI exited with status {error.returncode}.",
            file=sys.stderr,
        )
        print("Any resources already created remain in Azure.", file=sys.stderr)
        sys.exit(error.returncode or 1)
    except (EOFError, KeyboardInterrupt):
        print(
            "\nSetup cancelled. Any resources already created remain in Azure.",
            file=sys.stderr,
        )
        sys.exit(1)
