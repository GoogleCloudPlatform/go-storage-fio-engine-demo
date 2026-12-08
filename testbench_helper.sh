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
    kill "${TESTBENCH_PID}" 2>/dev/null || true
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

  # Start the testbench in the background
  # Deterministically allocate ports based on Bazel TEST_TARGET to avoid parallel conflicts
  local target="${TEST_TARGET:-//manual/test_$$}"
  local hash
  hash=$(echo -n "${target}" | sha256sum | cut -c1-8)
  local val=$(( 16#$hash ))
  local http_port=$(( 20000 + (val % 20000) * 2 ))
  local grpc_port=$(( http_port + 1 ))

  echo "Starting storage-testbench on HTTP port ${http_port} and gRPC port ${grpc_port} (Target: ${target})..."

  TESTBENCH_LOG="${TEST_TMPDIR}/testbench.log"
  # Run in background. We bind to localhost to be safe.
  "${testbench_server_bin}" \
    --bind="localhost:${http_port}" \
    --worker-class=sync \
    --threads=1 \
    --reload \
    --access-logfile=- \
    "testbench:run()" > "${TESTBENCH_LOG}" 2>&1 &
  TESTBENCH_PID=$!

  # Ensure cleanup on exit
  # Note: The caller should define their own traps if they want,
  # but this trap will ensure cleanup when the bash process exits.
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  # Wait for HTTP server to be ready
  echo "Waiting for storage-testbench HTTP server to be ready..."
  local ready=0
  for i in {1..30}; do
    if curl -s -o /dev/null http://localhost:${http_port}/; then
      echo "storage-testbench HTTP server is ready!"
      ready=1
      break
    fi
    sleep 1
  done

  if [[ ${ready} -ne 1 ]]; then
    echo "ERROR: storage-testbench HTTP server failed to start"
    exit 1
  fi

  # Start gRPC server
  echo "Starting gRPC server on port ${grpc_port}..."
  local grpc_status
  grpc_status=$(curl -s "http://localhost:${http_port}/start_grpc?port=${grpc_port}")
  echo "gRPC status: ${grpc_status}"

  # Wait a bit for gRPC server to start
  sleep 2

  # Invoke caller's callback with ports
  "${callback}" "${http_port}" "${grpc_port}"
}
