"""db-move.sh run against a stubbed kubectl."""

from __future__ import annotations

import os
import stat
import subprocess
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / ".github" / "scripts" / "db-move.sh"
LOCAL = "postgresql+asyncpg://app:localpw@postgresql.ns.svc:5432/app"
SHARED = "postgresql+asyncpg://tamagotchi:sharedpw@postgresql-rw.shared-x.svc:5432/tamagotchi"

# Cluster state lives in $STUB_DIR: url, replicas and the Job outcome.
KUBECTL_STUB = r"""#!/usr/bin/env bash
shift 2
echo "kubectl $*" >> "$STUB_DIR/calls"
case "$1 $2" in
  "get secret") base64 < "$STUB_DIR/url" ;;
  "get service") echo -n blue ;;
  "get pod") ;;
  "get job") cat "$STUB_DIR/job" ;;
  "patch secret")
    python3 -c 'import json,sys
print(json.load(sys.stdin)["stringData"]["database-url"], end="")' > "$STUB_DIR/url" ;;
  "scale deployment/github-tamagotchi-blue") echo "${3#--replicas=}" > "$STUB_DIR/replicas" ;;
  "rollout status") ;;
  "exec deployment/github-tamagotchi-blue")
    ! grep -qxF "$(cat "$STUB_DIR/unhealthy_url" 2>/dev/null)" <(cat "$STUB_DIR/url"; echo) ;;
  "create secret") cat > "$STUB_DIR/job_env" ;;
  "create configmap") echo "kind: ConfigMap" ;;
  "apply -f") cat >> "$STUB_DIR/applied"; [ ! -e "$STUB_DIR/apply_fails" ] ;;
  "delete job" | "delete secret") ;;
  "logs job/db-move") echo "[db-copy] done"; echo "noise that must stay hidden" ;;
  *) echo "unexpected: $*" >&2; exit 9 ;;
esac
"""


@pytest.fixture
def cluster(tmp_path: Path) -> Path:
    kubectl = tmp_path / "bin" / "kubectl"
    kubectl.parent.mkdir()
    kubectl.write_text(KUBECTL_STUB)
    kubectl.chmod(kubectl.stat().st_mode | stat.S_IEXEC)
    (tmp_path / "url").write_text(LOCAL)
    (tmp_path / "replicas").write_text("1\n")
    (tmp_path / "job").write_text("1/")
    return tmp_path


def run(cluster: Path, action: str, node: str = "") -> subprocess.CompletedProcess[str]:
    env = {
        **os.environ,
        "PATH": f"{cluster / 'bin'}:{os.environ['PATH']}",
        "STUB_DIR": str(cluster),
        "NS": "ns",
        "NODE": node,
        "LOCAL_URL": LOCAL,
        "SHARED_URL": SHARED,
        "POLL_SECONDS": "0",
    }
    result = subprocess.run(
        ["bash", str(SCRIPT), action], env=env, capture_output=True, text=True, timeout=60
    )
    output = result.stdout + result.stderr
    assert "localpw" not in output and "sharedpw" not in output
    return result


def state(cluster: Path) -> tuple[str, str]:
    return (cluster / "url").read_text(), (cluster / "replicas").read_text().strip()


def test_move_to_shared(cluster: Path) -> None:
    result = run(cluster, "to-shared")
    assert result.returncode == 0, result.stdout
    assert state(cluster) == (SHARED, "1")
    assert "noise" not in result.stdout
    job_env = (cluster / "job_env").read_text()
    assert "MODE=load" in job_env
    assert "TARGET_URL=postgresql://tamagotchi:" in job_env


def test_failed_copy_restarts_on_local(cluster: Path) -> None:
    (cluster / "job").write_text("/1")
    result = run(cluster, "to-shared")
    assert result.returncode == 1
    assert state(cluster) == (LOCAL, "1")


def test_failed_apply_is_not_read_as_success(cluster: Path) -> None:
    (cluster / "apply_fails").touch()
    result = run(cluster, "to-shared")
    assert result.returncode == 1
    assert state(cluster) == (LOCAL, "1")


def test_unhealthy_on_shared_switches_back(cluster: Path) -> None:
    (cluster / "unhealthy_url").write_text(SHARED)
    result = run(cluster, "to-shared")
    assert result.returncode == 1
    assert "healthy on its previous database" in result.stdout
    assert state(cluster) == (LOCAL, "1")


def test_switch_back_runs_no_copy(cluster: Path) -> None:
    (cluster / "url").write_text(SHARED)
    result = run(cluster, "to-local")
    assert result.returncode == 0, result.stdout
    assert state(cluster) == (LOCAL, "1")
    assert not (cluster / "job_env").exists()


def test_unknown_current_url_changes_nothing(cluster: Path) -> None:
    (cluster / "url").write_text("postgresql+asyncpg://other@elsewhere/app")
    result = run(cluster, "to-shared")
    assert result.returncode == 1
    assert "scale" not in (cluster / "calls").read_text()


def test_backup_leaves_the_app_alone(cluster: Path) -> None:
    result = run(cluster, "backup")
    assert result.returncode == 0, result.stdout
    assert "MODE=backup" in (cluster / "job_env").read_text()
    assert "scale" not in (cluster / "calls").read_text()
    assert "nodeSelector" not in (cluster / "applied").read_text()


def test_node_pin_reaches_the_job(cluster: Path) -> None:
    run(cluster, "backup", node="layer7-prod")
    assert "kubernetes.io/hostname: layer7-prod" in (cluster / "applied").read_text()
