@echo off
setlocal ENABLEDELAYEDEXPANSION

REM ============================================================================
REM run_test.bat - Full JMeter runner with summary, dashboard, and validation
REM Author: Giza - Perf Team
REM ============================================================================

:: --------------------------
:: Configuration
:: --------------------------
set TEST_PLAN=__main.jmx
set SUMMARY_PLAN=__summarize_influxdb.jmx
set PROPERTIES_FILE=run.properties
set JMETER_BIN=D:\apache-jmeter-5.6.3\bin\
set JMETER_JAR=%JMETER_BIN%ApacheJMeter.jar
set JVM_ARGS=-Dlog4j2.level=ERROR
set PAUSE_AT_END=true

:: --------------------------
:: Load project/test properties
:: --------------------------
for /f "tokens=1,2 delims==" %%a in ('findstr "_project_name" %PROPERTIES_FILE%') do set PNAME=%%b
for /f "tokens=1,2 delims==" %%a in ('findstr "_test_schedule" %PROPERTIES_FILE%') do set TSCHED=%%b
for /f "tokens=1,2 delims==" %%a in ('findstr "_influx_host" %PROPERTIES_FILE%') do set _influx_host=%%b
for /f "tokens=1,2 delims==" %%a in ('findstr "_influx_port" %PROPERTIES_FILE%') do set _influx_port=%%b
for /f "tokens=1,2 delims==" %%a in ('findstr "_influx_database" %PROPERTIES_FILE%') do set _influx_database=%%b
for /f "tokens=1,* delims==" %%a in ('findstr /b "load_generators=" run.properties') do set "LOAD_GENERATORS=%%b"
for /f "tokens=1,* delims==" %%a in ('findstr /b "remote_lg_path=" %PROPERTIES_FILE%') do set "REMOTE_LG_PATH=%%b"
set "REMOTE_LG_SHARE=%REMOTE_LG_PATH:C:\=C$\\%"

:: Generate timestamped run ID
for /f %%i in ('powershell -Command "Get-Date -Format yyyyMMdd_HHmmss"') do set TS=%%i
set RUN_ID=%PNAME%_%TSCHED%_%TS%
set OUT_DIR=out\%RUN_ID%
mkdir %OUT_DIR%

:: Set Influx and Grafana URLs
set INFLUX_LINK=http://%_influx_host%:%_influx_port%/query?db=%_influx_database%^&q=SELECT%%20*%%20FROM%%20jmeter_run_summary%%20WHERE%%20%%22run_id%%22=%%27%RUN_ID%%%27
set GRAFANA_LINK=http://grafana.local:3000/d/summary/summary-dashboard?var-run_id=%RUN_ID%

:: --------------------------
:: Execution Info
:: --------------------------
echo.
echo ============================================================
echo [INFO] Project         : %PNAME%
echo [INFO] Schedule        : %TSCHED%
echo [INFO] Run ID          : %RUN_ID%
echo [INFO] Output Folder   : %OUT_DIR%
if defined LOAD_GENERATORS (
    echo [INFO] Load Mode      : Distributed [%LOAD_GENERATORS%]
    set DISTRIBUTED=-R%LOAD_GENERATORS%
    echo [INFO] Validating connectivity to load generators...
    for %%g in (%LOAD_GENERATORS:,= %) do (
        echo [CHECK] Pinging %%g...
        ping -n 1 -w 1000 %%g >nul
        if errorlevel 1 (
            echo [ERROR] Load generator %%g is unreachable.
            goto :end
        ) else (
            echo [OK] Load generator %%g is reachable.
        )
    )
) else (
    echo [INFO] Load Mode      : Master-only
    set DISTRIBUTED=
)
echo [INFO] Grafana Live View: %GRAFANA_LINK%
echo ============================================================
echo.

:: --------------------------
:: Validate JMeter environment
:: --------------------------
if not exist %JMETER_JAR% (
    echo [ERROR] JMeter jar not found: %JMETER_JAR%
    goto :end
)
if not exist %JMETER_BIN%jmeter.bat (
    echo [ERROR] jmeter.bat not found in: %JMETER_BIN%
    goto :end
)
if not exist %TEST_PLAN% (
    echo [ERROR] Test plan not found: %TEST_PLAN%
    goto :end
)
if not exist %SUMMARY_PLAN% (
    echo [ERROR] Summary plan not found: %SUMMARY_PLAN%
    goto :end
)
if not exist %PROPERTIES_FILE% (
    echo [ERROR] Properties file not found: %PROPERTIES_FILE%
    goto :end
)

:: --------------------------
:: Ensure InfluxDB DB exists
:: --------------------------
echo [INFO] Checking if InfluxDB database exists: %_influx_database%
curl -s "http://%_influx_host%:%_influx_port%/query?q=SHOW+DATABASES" > influx_check.tmp

findstr /i "\"%_influx_database%\"" influx_check.tmp >nul
if errorlevel 1 (
    echo [INFO] Database not found. Creating: %_influx_database%
    curl -s -X POST "http://%_influx_host%:%_influx_port%/query" --data "q=CREATE DATABASE %_influx_database%" >nul
    echo [INFO] Database created.
) else (
    echo [INFO] InfluxDB database confirmed: %_influx_database%
)
del influx_check.tmp >nul 2>&1

:: --------------------------
:: Distribute test files to Load Generators
:: --------------------------
if defined LOAD_GENERATORS (
    echo [INFO] Preparing remote LGs for distributed test...

    if exist jmeter_logs (
        echo [INFO] Cleaning previous jmeter_logs...
        rmdir /s /q jmeter_logs
    )
    mkdir jmeter_logs

    for %%g in (%LOAD_GENERATORS:,= %) do (
        echo [SYNC] Syncing test files to %%g...

        powershell -Command "Invoke-Command -ComputerName %%g -ScriptBlock {New-Item -ItemType Directory -Force -Path 'D:\jmeter_run\test_data'}"

        xcopy /y __main.jmx \\%%g\%REMOTE_LG_SHARE%\
        if errorlevel 1 (
            echo [ERROR] Failed to copy '__main.jmx' to %%g!
            goto :end
        )

        xcopy /y scenarios.jmx \\%%g\%REMOTE_LG_SHARE%\
        if errorlevel 1 (
            echo [ERROR] Failed to copy 'scenarios.jmx' to %%g!
            goto :end
        )

        xcopy /y run.properties \\%%g\%REMOTE_LG_SHARE%\
        if errorlevel 1 (
            echo [ERROR] Failed to copy 'run.properties' to %%g!
            goto :end
        )

        xcopy /y workload.csv \\%%g\%REMOTE_LG_SHARE%\
        if errorlevel 1 (
            echo [ERROR] Failed to copy 'workload.csv' to %%g!
            goto :end
        )

        xcopy /s /y test_data\* \\%%g\%REMOTE_LG_SHARE%\test_data\
        if errorlevel 1 (
            echo [ERROR] Failed to sync 'test_data\' to %%g!
            goto :end
        ) else (
            echo [OK] Files successfully synced to %%g
        )
    )
)

:: --------------------------
:: Execute Main Test
:: --------------------------
echo [INFO] Starting JMeter test...
call %JMETER_BIN%jmeter.bat %JVM_ARGS% ^
  -n ^
  -t %TEST_PLAN% ^
  -q %PROPERTIES_FILE% ^
  -J_run_id=%RUN_ID% ^
  -l %OUT_DIR%\results.jtl ^
  %DISTRIBUTED%
if errorlevel 1 (
    echo [ERROR] Test failed.
    goto :end
)
echo [INFO] Test execution complete.

:: --------------------------
:: Collect Results and Logs from Load Generators
:: --------------------------
if defined LOAD_GENERATORS (
    echo [INFO] Collecting logs and outputs from LGs...

    for %%g in (%LOAD_GENERATORS:,= %) do (
        echo [FETCH] LG: %%g
        mkdir jmeter_logs\%%g

        REM Copy jmeter.log
        copy "\\%%g\%REMOTE_LG_SHARE%\jmeter.log" "jmeter_logs\%%g\jmeter.log" >nul 2>&1
        if errorlevel 1 (
            echo [WARN] Could not retrieve jmeter.log from %%g
        ) else (
            echo [OK] jmeter.log collected from %%g
        )

        REM Copy out/ folder contents if present
        if exist "\\%%g\%REMOTE_LG_SHARE%\out" (
            xcopy /s /y "\\%%g\%REMOTE_LG_SHARE%\out\*" "out\from_%%g\" >nul
            echo [OK] Output files collected from %%g
        ) else (
            echo [WARN] No 'out' folder found on %%g
        )
    )
)


:: --------------------------
:: Generate Dashboard
:: --------------------------
if exist "%OUT_DIR%\results.jtl" (
    echo [INFO] Generating HTML dashboard...
    call %JMETER_BIN%jmeter.bat %JVM_ARGS% ^
      -g "%OUT_DIR%\results.jtl" ^
      -o "%OUT_DIR%\html_report"
    echo [INFO] Dashboard saved to: %OUT_DIR%\html_report
) else (
    echo [WARNING] results.jtl not found — skipping dashboard generation
)

:: --------------------------
:: Run Summary Job
:: --------------------------
echo [INFO] Running summary job...
call %JMETER_BIN%jmeter.bat %JVM_ARGS% ^
  -n ^
  -t %SUMMARY_PLAN% ^
  -J_run_id=%RUN_ID% ^
  -q %PROPERTIES_FILE%
if errorlevel 1 (
    echo [ERROR] Summary failed.
    goto :end
)
echo [INFO] Summary job complete.

:: --------------------------
:: Final Output
:: --------------------------
echo.
echo ============================================================
echo [DONE] Run Complete: %RUN_ID%
echo [INFO] Output Folder : %OUT_DIR%
echo [INFO] InfluxDB Query: "%INFLUX_LINK%"
echo [INFO] Grafana View  : %GRAFANA_LINK%
echo ============================================================

:end
if /i "%PAUSE_AT_END%"=="true" pause
