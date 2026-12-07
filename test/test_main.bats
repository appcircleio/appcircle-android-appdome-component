#!/usr/bin/env bats
# Unit tests for main.sh. Run with: bats test/
# curl, git and appdome_api.sh are always stubbed; tests only touch $BATS_TEST_TMPDIR.

bats_require_minimum_version 1.5.0

MAIN_SH="$BATS_TEST_DIRNAME/../main.sh"

setup() {
    TMP="$BATS_TEST_TMPDIR"
    STUB_LOG="$TMP/calls.log"
    : > "$STUB_LOG"
    export STUB_LOG

    STUB_BIN="$TMP/bin"
    mkdir -p "$STUB_BIN"

    # curl: record the call and create the --output file.
    cat > "$STUB_BIN/curl" <<'STUB'
#!/bin/bash
echo "curl $*" >> "$STUB_LOG"
[ -n "${STUB_CURL_FAIL:-}" ] && exit 22
out=""
while [ $# -gt 0 ]; do
    if [ "$1" = "--output" ]; then out="$2"; shift; fi
    shift
done
[ -n "$out" ] && touch "$out"
exit 0
STUB

    # git: record the call and fake the appdome-api-bash checkout.
    cat > "$STUB_BIN/git" <<'STUB'
#!/bin/bash
echo "git $*" >> "$STUB_LOG"
mkdir -p appdome-api-bash
cat > appdome-api-bash/appdome_api.sh <<'API'
#!/bin/bash
echo "appdome_api.sh $*" >> "$STUB_LOG"
while [ $# -gt 0 ]; do
    case "$1" in
        --output|--certificate_output) touch "$2"; shift ;;
    esac
    shift
done
API
chmod +x appdome-api-bash/appdome_api.sh
STUB
    chmod +x "$STUB_BIN"/*

    # Workspace for subprocess runs of main.sh.
    WORK="$TMP/work"
    REPO="$TMP/repo"
    OUT="$TMP/output"
    mkdir -p "$WORK" "$REPO" "$OUT"
    touch "$REPO/app.apk" "$TMP/release.jks"

    # Load the functions only; the guarded main() must not run.
    source "$MAIN_SH"
}

# run_main [VAR=value ...]: run main.sh as a subprocess with a valid default
# environment. Arguments override it; "VAR=" sets empty, "-VAR" unsets.
run_main() {
    local -a env_args=(
        "PATH=$STUB_BIN:$PATH"
        "STUB_LOG=$STUB_LOG"
        "AC_APPDOME_APP_PATH=$REPO/app.apk"
        "AC_APPDOME_API_KEY=api-key"
        "AC_APPDOME_FUSION_SET_ID=fusion-id"
        "AC_APPDOME_TEAM_ID=team-id"
        "AC_APPDOME_SIGN_METHOD=Private-Signing"
        "AC_APPDOME_GP_SIGNING=false"
        "AC_APPDOME_BUILD_LOGS=false"
        "AC_ANDROID_KEYSTORE_PATH=$TMP/release.jks"
        "AC_ANDROID_KEYSTORE_PASSWORD=ks-pass"
        "AC_ANDROID_ALIAS=ks-alias"
        "AC_ANDROID_ALIAS_PASSWORD=alias-pass"
        "AC_REPOSITORY_DIR=$REPO"
        "AC_GOOGLE_SIGN_FINGERPRINT=AA:BB"
        "AC_ENV_FILE_PATH=$TMP/env"
        "AC_OUTPUT_DIR=$OUT"
    )
    local arg i
    for arg in "$@"; do
        if [[ "$arg" == -* ]]; then
            for i in "${!env_args[@]}"; do
                [[ "${env_args[$i]}" == "${arg#-}="* ]] && unset 'env_args[i]'
            done
        else
            env_args+=("$arg")
        fi
    done
    cd "$WORK"
    run --separate-stderr env -i "${env_args[@]}" bash "$MAIN_SH"
}

# refute_grep <pattern> <file>: fail if the fixed string appears in file.
# (A bare `! grep` does not fail a bats test unless it is the last command.)
refute_grep() {
    if grep -qF -- "$1" "$2"; then
        echo "unexpected '$1' in $2:" >&2
        cat "$2" >&2
        return 1
    fi
}

# ---------------------------------------------------------------------------
# Sourcing
# ---------------------------------------------------------------------------

@test "sourcing main.sh defines functions without running main" {
    run --separate-stderr bash -c 'source "$1"; type -t download_file; type -t main; echo "app=${APPDOME_APP_PATH-unset}"' _ "$MAIN_SH"
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "function" ]
    [ "${lines[1]}" = "function" ]
    [ "${lines[2]}" = "app=unset" ]
    [ -z "$stderr" ]
}

# ---------------------------------------------------------------------------
# download_file
# ---------------------------------------------------------------------------

@test "download_file: downloads the URL and prints the file name without query string" {
    PATH="$STUB_BIN:$PATH"
    cd "$TMP"

    run --separate-stderr download_file "https://example.com/builds/app.apk?token=abc"
    [ "$status" -eq 0 ]
    [ "${lines[${#lines[@]}-1]}" = "app.apk" ]
    [ "$(cat "$STUB_LOG")" = "curl -L https://example.com/builds/app.apk?token=abc --output app.apk" ]
    [ -f "$TMP/app.apk" ]
    [ -z "$stderr" ]
}

@test "download_file: URL without query string keeps its base name" {
    PATH="$STUB_BIN:$PATH"
    cd "$TMP"

    run --separate-stderr download_file "https://example.com/app-release.aab"
    [ "$status" -eq 0 ]
    [ "${lines[${#lines[@]}-1]}" = "app-release.aab" ]
    [ "$(cat "$STUB_LOG")" = "curl -L https://example.com/app-release.aab --output app-release.aab" ]
}

@test "download_file: fails with a message when the location is empty" {
    PATH="$STUB_BIN:$PATH"

    run --separate-stderr download_file ""
    [ "$status" -eq 1 ]
    [ "$stderr" = "ERROR: download_file: file location is empty." ]
    [ ! -s "$STUB_LOG" ]
}

@test "download_file: fails with a message when no argument is given" {
    PATH="$STUB_BIN:$PATH"

    run --separate-stderr download_file
    [ "$status" -eq 1 ]
    [ "$stderr" = "ERROR: download_file: file location is empty." ]
    [ ! -s "$STUB_LOG" ]
}

@test "download_file: fails with a message when curl fails" {
    PATH="$STUB_BIN:$PATH"
    export STUB_CURL_FAIL=1
    cd "$TMP"

    run --separate-stderr download_file "https://example.com/app.apk"
    [ "$status" -eq 1 ]
    [ "$stderr" = "ERROR: download_file: failed to download 'https://example.com/app.apk'." ]
    refute_grep "app.apk" <(printf '%s\n' "${lines[@]:1}")
}

# ---------------------------------------------------------------------------
# Environment validation (main.sh as a subprocess)
# ---------------------------------------------------------------------------

assert_required() {
    local name=$1
    run_main "-$name"
    [ "$status" -eq 1 ]
    [ "$stderr" = "ERROR: Required environment variable '$name' is missing or empty." ]

    run_main "$name="
    [ "$status" -eq 1 ]
    [ "$stderr" = "ERROR: Required environment variable '$name' is missing or empty." ]

    # Validation happens before any external command.
    [ ! -s "$STUB_LOG" ]
}

@test "env: AC_APPDOME_APP_PATH missing or empty fails" {
    assert_required AC_APPDOME_APP_PATH
}

@test "env: AC_APPDOME_API_KEY missing or empty fails" {
    assert_required AC_APPDOME_API_KEY
}

@test "env: AC_APPDOME_FUSION_SET_ID missing or empty fails" {
    assert_required AC_APPDOME_FUSION_SET_ID
}

@test "env: AC_APPDOME_SIGN_METHOD missing or empty fails" {
    assert_required AC_APPDOME_SIGN_METHOD
}

@test "env: AC_REPOSITORY_DIR missing or empty fails" {
    assert_required AC_REPOSITORY_DIR
}

@test "env: AC_ANDROID_KEYSTORE_PATH missing or empty fails" {
    local msg="ANDROID_KEYSTORE_PATH must be provided. Please select a keystore from Configuration for Signing. Exiting."
    run_main -AC_ANDROID_KEYSTORE_PATH
    [ "$status" -eq 1 ]
    [ "$stderr" = "$msg" ]

    run_main AC_ANDROID_KEYSTORE_PATH=
    [ "$status" -eq 1 ]
    [ "$stderr" = "$msg" ]
    [ ! -s "$STUB_LOG" ]
}

@test "env: AC_GOOGLE_SIGN_FINGERPRINT missing or empty fails when Google Play signing is on" {
    local msg="AC_GOOGLE_SIGN_FINGERPRINT must be provided as a Secret for Google Play signing. Exiting."
    run_main AC_APPDOME_GP_SIGNING=true -AC_GOOGLE_SIGN_FINGERPRINT
    [ "$status" -eq 1 ]
    [ "$stderr" = "$msg" ]

    run_main AC_APPDOME_GP_SIGNING=true AC_GOOGLE_SIGN_FINGERPRINT=
    [ "$status" -eq 1 ]
    [ "$stderr" = "$msg" ]
    [ ! -s "$STUB_LOG" ]
}

@test "env: AC_GOOGLE_SIGN_FINGERPRINT missing or empty is allowed when Google Play signing is off" {
    run_main -AC_GOOGLE_SIGN_FINGERPRINT
    [ "$status" -eq 0 ]
    refute_grep "--signing_fingerprint" "$STUB_LOG"

    run_main AC_GOOGLE_SIGN_FINGERPRINT=
    [ "$status" -eq 0 ]
    refute_grep "--signing_fingerprint" "$STUB_LOG"
}

# Optional inputs keep their previous behaviour: missing/empty is not an error.

@test "env: AC_APPDOME_TEAM_ID missing or empty is optional and omits --team_id" {
    run_main -AC_APPDOME_TEAM_ID
    [ "$status" -eq 0 ]
    refute_grep "--team_id" "$STUB_LOG"

    run_main AC_APPDOME_TEAM_ID=
    [ "$status" -eq 0 ]
    refute_grep "--team_id" "$STUB_LOG"
}

@test "env: AC_APPDOME_GP_SIGNING missing or empty defaults to false" {
    run_main -AC_APPDOME_GP_SIGNING
    [ "$status" -eq 0 ]
    refute_grep "--google_play_signing" "$STUB_LOG"

    run_main AC_APPDOME_GP_SIGNING=
    [ "$status" -eq 0 ]
    refute_grep "--google_play_signing" "$STUB_LOG"
}

@test "env: AC_APPDOME_BUILD_LOGS missing or empty defaults to false" {
    run_main -AC_APPDOME_BUILD_LOGS
    [ "$status" -eq 0 ]
    refute_grep " -bl" "$STUB_LOG"

    run_main AC_APPDOME_BUILD_LOGS=
    [ "$status" -eq 0 ]
    refute_grep " -bl" "$STUB_LOG"
}

# ---------------------------------------------------------------------------
# Composed commands (main.sh as a subprocess, toolchain stubbed)
# ---------------------------------------------------------------------------

@test "main: Private-Signing composes the appdome_api.sh call and writes outputs" {
    run_main
    [ "$status" -eq 0 ]

    expected="git clone https://github.com/Appdome/appdome-api-bash.git
appdome_api.sh --api_key api-key --app $REPO/app.apk --fusion_set_id fusion-id --team_id team-id --private_signing --output $REPO/Appdome_app.apk --certificate_output $REPO/certificate.pdf"
    [ "$(cat "$STUB_LOG")" = "$expected" ]

    [ "$(cat "$TMP/env")" = "AC_APPDOME_SECURED_APK_PATH=$REPO/Appdome_app.apk
AC_APPDOME_CERTIFICATE_PATH=$REPO/certificate.pdf" ]
    [ -f "$OUT/Appdome_app.apk" ]
    [ -f "$OUT/certificate.pdf" ]
    [ -f "$TMP/release.jks.keystore" ]
}

@test "main: Auto-Dev-Signing passes --auto_dev_private_signing" {
    run_main AC_APPDOME_SIGN_METHOD=Auto-Dev-Signing
    [ "$status" -eq 0 ]
    grep -qF "appdome_api.sh --api_key api-key --app $REPO/app.apk --fusion_set_id fusion-id --team_id team-id --auto_dev_private_signing --output $REPO/Appdome_app.apk --certificate_output $REPO/certificate.pdf" "$STUB_LOG"
}

@test "main: On-Appdome passes keystore credentials" {
    run_main AC_APPDOME_SIGN_METHOD=On-Appdome
    [ "$status" -eq 0 ]
    grep -qF "appdome_api.sh --api_key api-key --app $REPO/app.apk --fusion_set_id fusion-id --team_id team-id --sign_on_appdome --keystore $TMP/release.jks.keystore --keystore_pass ks-pass --keystore_alias ks-alias --key_pass alias-pass --output $REPO/Appdome_app.apk --certificate_output $REPO/certificate.pdf" "$STUB_LOG"
}

@test "main: Google Play signing and build logs add their flags" {
    run_main AC_APPDOME_GP_SIGNING=true AC_APPDOME_BUILD_LOGS=true
    [ "$status" -eq 0 ]
    grep -qF -- "--private_signing --google_play_signing --signing_fingerprint AA:BB -bl --output" "$STUB_LOG"
}

@test "main: .aab app writes AC_APPDOME_SECURED_AAB_PATH" {
    touch "$REPO/app.aab"
    run_main AC_APPDOME_APP_PATH="$REPO/app.aab"
    [ "$status" -eq 0 ]
    grep -qxF "AC_APPDOME_SECURED_AAB_PATH=$REPO/Appdome_app.aab" "$TMP/env"
}

@test "main: unsupported app extension fails with a message" {
    run_main AC_APPDOME_APP_PATH="$REPO/app.zip"
    [ "$status" -eq 1 ]
    [ "${lines[${#lines[@]}-1]}" = "Secured app output is undefined: $REPO/Appdome_app.zip" ]
}

@test "main: URL app path is downloaded with curl" {
    run_main AC_APPDOME_APP_PATH="https://example.com/app.apk?token=abc"
    grep -qxF "curl -L https://example.com/app.apk?token=abc --output app.apk" "$STUB_LOG"
}
