# Copyright 2026 Google LLC
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.

# Shared helper for starting and stopping storage-testbench.
# Source this script and call `run_with_testbench`.

# Tear down storage-testbench and dump its log on non-zero exit.
cleanup() {
  local exit_code=$?
  set +e
  if [[ -n "${TESTBENCH_PID:-}" ]]; then
    echo "Tearing down storage-testbench (PID ${TESTBENCH_PID})...."
    # Use SIGTERM first, then escalate quickly to SIGKILL on the process group
    # because storage-testbench's BidiReadObject leaks non-daemon Timer(10)
    # threads that otherwise block graceful worker shutdown for 10 seconds.
    kill -TERM -- "-${TESTBENCH_PID}" 2>/dev/null || true
    for _ in {1..10}; do
      if ! kill -0 -- "-${TESTBENCH_PID}" 2>/dev/null; then
        break
      fi
      sleep 0.05
    done
    kill -KILL -- "-${TESTBENCH_PID}" 2>/dev/null || true
    wait "${TESTBENCH_PID}" 2>/dev/null || true
  fi
  if [[ ${exit_code} -ne 0 && -f "${TESTBENCH_LOG:-}" ]]; then
    echo "--- testbench.log ---"
    cat "${TESTBENCH_LOG}"
    echo "---------------------"
  fi
}

# Function to run storage-testbench and execute a callback.
# Usage: run_with_testbench <testbench_server_bin> <callback_fn>
#
# The callback_fn will be invoked with the following arguments:
#   callback_fn <http_port> <grpc_port>
#
# Parameters:
#   - http_port: The port the storage-testbench HTTP/REST emulator server is running on.
#   - grpc_port: The port the storage-testbench gRPC emulator server is running on.
run_with_testbench() {
  local testbench_server_bin=$1
  local callback=$2

  if [[ ! -x "${testbench_server_bin}" ]]; then
    echo "ERROR: storage-testbench server not found or not executable at ${testbench_server_bin}"
    exit 1
  fi

  TESTBENCH_LOG="${TEST_TMPDIR}/testbench.log"
  local port_file="${TEST_TMPDIR}/http_port"
  local gunicorn_conf="${TEST_TMPDIR}/gunicorn_conf.py"
  rm -f "${port_file}" "${port_file}.tmp"
  cat > "${gunicorn_conf}" <<'EOF'
import os

def when_ready(server):
    port = server.LISTENERS[0].getsockname()[1]
    port_file = os.environ["TESTBENCH_PORT_FILE"]
    tmp_file = port_file + ".tmp"
    with open(tmp_file, "w", encoding="utf-8") as f:
        f.write(f"{port}\n")
    os.replace(tmp_file, port_file)
EOF

  # Run storage-testbench directly in its own process group so cleanup
  # terminates the master and worker cleanly with no orphaned child processes.
  local had_monitor=0
  if [[ $- == *m* ]]; then
    had_monitor=1
  fi
  set -m
  PYTHONUNBUFFERED=1 TESTBENCH_PORT_FILE="${port_file}" "${testbench_server_bin}" \
    --bind="127.0.0.1:0" \
    --worker-class=sync \
    --threads=1 \
    --config="${gunicorn_conf}" \
    --access-logfile=- \
    "testbench:run()" > "${TESTBENCH_LOG}" 2>&1 &
  TESTBENCH_PID=$!
  if [[ ${had_monitor} -eq 0 ]]; then
    set +m
  fi

  # Ensure cleanup on exit
  # Note: The caller should define their own traps if they want,
  # but this trap will ensure cleanup when the bash process exits.
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  # Wait for HTTP server to bind an ephemeral port and become ready
  echo "Waiting for storage-testbench HTTP server to be ready..."
  local http_port=""
  local ready=0
  for _ in {1..300}; do
    if ! kill -0 "${TESTBENCH_PID}" 2>/dev/null; then
      echo "ERROR: storage-testbench exited unexpectedly"
      exit 1
    fi
    if [[ -z "${http_port}" && -s "${port_file}" ]]; then
      http_port=$(<"${port_file}")
    fi
    if [[ -n "${http_port}" ]] && curl -sSf --max-time 5 -o /dev/null "http://127.0.0.1:${http_port}/"; then
      echo "storage-testbench HTTP server is ready on port ${http_port}!"
      ready=1
      break
    fi
    sleep 0.1
  done

  if [[ ${ready} -ne 1 ]]; then
    echo "ERROR: storage-testbench HTTP server failed to start"
    exit 1
  fi

  # Start gRPC server synchronously on an OS-assigned free port
  echo "Starting gRPC server..."
  local grpc_port
  grpc_port=$(curl -sSf --max-time 5 "http://127.0.0.1:${http_port}/start_grpc?port=0")
  if [[ ! "${grpc_port}" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: failed to start gRPC server (response: ${grpc_port})"
    exit 1
  fi
  echo "storage-testbench gRPC server is ready on port ${grpc_port}!"

  # Invoke caller's callback with ports
  "${callback}" "${http_port}" "${grpc_port}"
}
