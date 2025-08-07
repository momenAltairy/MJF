#!/bin/bash

JMETER_BIN="/opt/apache-jmeter-5.6.3/bin"
RUN_ID="docker_run_$(date +%Y%m%d_%H%M%S)"
OUT_DIR="/test/out/$RUN_ID"
mkdir -p "$OUT_DIR"

echo "Running distributed test with run_id: $RUN_ID"
echo "Results will be saved in: $OUT_DIR"

$JMETER_BIN/jmeter \
  -n \
  -t /test/__main.jmx \
  -q /test/run.properties \
  -J_run_id=$RUN_ID \
  -l "$OUT_DIR/results.jtl" \
  -e -o "$OUT_DIR/html_report" \
  -R jmeter-worker1,jmeter-worker2
