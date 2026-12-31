"""Isolated network infrastructure for the dev-podman test suites.

Each run gets its own proxy container, internal and egress networks and a
free internal subnet, so tests never restart or reconfigure the shared
`devpod-proxy` that running development sessions use.
"""

import ipaddress
import json
import random
import subprocess

PODMAN = "/usr/bin/podman"
REAL_PROXY = "devpod-proxy"


def _podman(args, env):
    return subprocess.run([PODMAN, *args], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)


def names(run):
    return {"proxy_name": f"devpod-test-proxy-{run}", "internal_network": f"devpod-test-int-{run}",
            "egress_network": f"devpod-test-egress-{run}"}


def _used_subnets(env):
    p = _podman(["network", "ls", "--format", "json"], env)
    used = []
    for net in json.loads(p.stdout or b"[]"):
        for sn in net.get("subnets") or []:
            try:
                used.append(ipaddress.ip_network(sn["subnet"]))
            except (KeyError, ValueError):
                pass
    return used


def policy_section(run, env):
    """The [network] section for a test policy.toml."""
    used = _used_subnets(env)
    rng = random.Random(run)
    for _ in range(200):
        net = ipaddress.ip_network(f"10.213.{rng.randrange(100, 250)}.0/24")
        if not any(net.overlaps(u) for u in used):
            break
    else:
        raise RuntimeError("no free test subnet in 10.213.100-249.0/24")
    n = names(run)
    return (f'\n[network]\nproxy_name = "{n["proxy_name"]}"\ninternal_network = "{n["internal_network"]}"\n'
            f'egress_network = "{n["egress_network"]}"\nsubnet = "{net}"\nproxy_ip = "{net[2]}"\n')


def proxy_state(env):
    """(container id, started-at) of the shared proxy, or None."""
    p = _podman(["container", "inspect", REAL_PROXY], env)
    if p.returncode != 0:
        return None
    rec = json.loads(p.stdout)[0]
    return rec["Id"], rec["State"].get("StartedAt"), rec["State"].get("Running")


def cleanup(run, env):
    n = names(run)
    _podman(["rm", "-f", "-t", "2", n["proxy_name"]], env)
    for net in (n["internal_network"], n["egress_network"]):
        _podman(["network", "rm", "-f", net], env)
