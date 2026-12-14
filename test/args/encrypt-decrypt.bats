#!/usr/bin/env bats
# encrypt and decrypt: the in-container gpg scripts (run in MYSQL_CLIENT_IMAGE, which has gpg and POSIX
# sh, as the backup-tools image does) and the host utilities (BACKUP_TOOLS_IMAGE points them at the same
# image, so no test needs the 1 GB backup-tools one).

load ../helpers

setup() {
    cd "$BATS_TEST_TMPDIR"
    export BACKUP_TOOLS_IMAGE=$MYSQL_CLIENT_IMAGE
    export ARCHIVE_PASSWORD='s3cret pass!'
    printf 'hello\nworld\n' > plain.txt
    mkdir -p stub
    # A gpg that records its arguments in /w/gpg-argv, then runs the real one.
    cat > stub/gpg <<'STUB'
#!/bin/sh
printf '%s\n' "$@" > /w/gpg-argv
exec /usr/bin/gpg "$@"
STUB
    chmod +x stub/gpg
}
teardown() { common_teardown; }

# Runs an in-container script in the image, in the test's directory (mounted as /w).
incontainer() { # <script> <args...>
    local script=$1; shift
    docker run -i --rm --entrypoint sh -u "$(id -u):$(id -g)" -e ARCHIVE_PASSWORD -e MESSAGE_PREFIX \
        -v "$UTILS/lib/in-container:/ic:ro" -v "$BATS_TEST_TMPDIR:/w" -w /w \
        "$MYSQL_CLIENT_IMAGE" "/ic/$script" "$@"
}
# The same, with the recording gpg in front.
incontainer_stub() { # <script> <args...>
    local script=$1; shift
    docker run -i --rm --entrypoint sh -u "$(id -u):$(id -g)" -e ARCHIVE_PASSWORD \
        -v "$UTILS/lib/in-container:/ic:ro" -v "$BATS_TEST_TMPDIR:/w" -v "$BATS_TEST_TMPDIR/stub/gpg:/usr/local/bin/gpg:ro" \
        -w /w "$MYSQL_CLIENT_IMAGE" "/ic/$script" "$@"
}

@test "encrypt.sh then decrypt.sh gives back the same bytes" {
    run incontainer encrypt.sh --passphrase-var=ARCHIVE_PASSWORD --output=plain.gpg < plain.txt
    assert_success
    assert [ -s plain.gpg ]
    run ! cmp -s plain.txt plain.gpg
    run --separate-stderr incontainer decrypt.sh --passphrase-var=ARCHIVE_PASSWORD plain.gpg
    assert_success
    assert_equal "$output" "$(cat plain.txt)"
    # Stdin to stdout too, and binary-safe.
    head -c 100000 /dev/urandom > random.bin
    incontainer encrypt.sh --passphrase-var=ARCHIVE_PASSWORD < random.bin > random.gpg
    incontainer decrypt.sh --passphrase-var=ARCHIVE_PASSWORD < random.gpg > random.out
    cmp random.bin random.out
}

@test "decrypt.sh with the wrong passphrase says so and prints nothing else" {
    incontainer encrypt.sh --passphrase-var=ARCHIVE_PASSWORD --output=plain.gpg < plain.txt
    ARCHIVE_PASSWORD=wrong run --separate-stderr incontainer decrypt.sh --passphrase-var=ARCHIVE_PASSWORD plain.gpg
    assert_failure 1
    assert_equal "$output" ""
    assert_equal "$stderr" "error: couldn't decrypt plain.gpg (is ARCHIVE_PASSWORD right?)"
}

@test "decrypt.sh takes --name for the message, and MESSAGE_PREFIX goes before it" {
    incontainer encrypt.sh --passphrase-var=ARCHIVE_PASSWORD --output=plain.gpg < plain.txt
    ARCHIVE_PASSWORD=wrong MESSAGE_PREFIX='pihx-restore: ' run --separate-stderr \
        incontainer decrypt.sh --passphrase-var=ARCHIVE_PASSWORD --name=openmrs-db.sql.gpg plain.gpg
    assert_failure 1
    assert_equal "$stderr" "pihx-restore: error: couldn't decrypt openmrs-db.sql.gpg (is ARCHIVE_PASSWORD right?)"
}

@test "decrypt.sh names stdin's input by --name, or 'the input' without one" {
    incontainer encrypt.sh --passphrase-var=ARCHIVE_PASSWORD < plain.txt > plain.gpg
    ARCHIVE_PASSWORD=wrong run --separate-stderr incontainer decrypt.sh --passphrase-var=ARCHIVE_PASSWORD < plain.gpg
    assert_failure 1
    assert_equal "$stderr" "error: couldn't decrypt the input (is ARCHIVE_PASSWORD right?)"
}

@test "decrypt.sh reports a cut-short file the same way" {
    head -c 200000 /dev/urandom > random.bin
    incontainer encrypt.sh --passphrase-var=ARCHIVE_PASSWORD --output=random.gpg < random.bin
    head -c 100000 random.gpg > cut.gpg
    run --separate-stderr incontainer decrypt.sh --passphrase-var=ARCHIVE_PASSWORD cut.gpg
    assert_failure 1
    assert_equal "$stderr" "error: couldn't decrypt cut.gpg (is ARCHIVE_PASSWORD right?)"
}

@test "decrypt.sh reports a damaged file the same way" {
    head -c 200000 /dev/urandom > random.bin
    incontainer encrypt.sh --passphrase-var=ARCHIVE_PASSWORD --output=random.gpg < random.bin
    # Byte 150000 inverted, so it always differs (writing a fixed byte leaves it unchanged 1 time in 256).
    local byte
    byte=$(od -An -tu1 -j150000 -N1 random.gpg | tr -d ' ')
    printf "\\$(printf '%03o' $(( 255 - byte )))" | dd of=random.gpg bs=1 seek=150000 conv=notrunc 2>/dev/null
    run --separate-stderr incontainer decrypt.sh --passphrase-var=ARCHIVE_PASSWORD random.gpg
    assert_failure 1
    assert_equal "$stderr" "error: couldn't decrypt random.gpg (is ARCHIVE_PASSWORD right?)"
}

@test "encrypt.sh and decrypt.sh refuse an unset or empty passphrase variable, naming it" {
    for script in encrypt.sh decrypt.sh; do
        ARCHIVE_PASSWORD= run --separate-stderr incontainer "$script" --passphrase-var=ARCHIVE_PASSWORD < plain.txt
        assert_failure 2
        assert_equal "$stderr" "error: ARCHIVE_PASSWORD must be set"
        run --separate-stderr incontainer "$script" --passphrase-var=NOT_SET_ANYWHERE < plain.txt
        assert_failure 2
        assert_equal "$stderr" "error: NOT_SET_ANYWHERE must be set"
    done
}

@test "encrypt.sh requires --passphrase-var and refuses unknown arguments" {
    run --separate-stderr incontainer encrypt.sh < plain.txt
    assert_failure 2
    assert_equal "$stderr" "error: --passphrase-var is required"
    run --separate-stderr incontainer encrypt.sh --passphrase-var=ARCHIVE_PASSWORD --bogus < plain.txt
    assert_failure 2
    assert_equal "$stderr" "error: unknown argument: --bogus"
}

@test "encrypt.sh refuses an existing --output and leaves it alone" {
    echo keep > plain.gpg
    run --separate-stderr incontainer encrypt.sh --passphrase-var=ARCHIVE_PASSWORD --output=plain.gpg < plain.txt
    assert_failure 2
    assert_equal "$stderr" "error: plain.gpg already exists"
    assert_equal "$(cat plain.gpg)" keep
}

@test "gpg gets a strong cipher, no compression, and the passphrase on fd 3 only" {
    incontainer_stub encrypt.sh --passphrase-var=ARCHIVE_PASSWORD --output=plain.gpg < plain.txt
    run cat gpg-argv
    assert_output --partial -- '--cipher-algo
AES256'
    assert_output --partial -- '--compress-algo
none'
    assert_output --partial -- '--passphrase-fd
3'
    refute_output --partial 's3cret'
    run incontainer_stub decrypt.sh --passphrase-var=ARCHIVE_PASSWORD plain.gpg
    assert_success
    run cat gpg-argv
    assert_output --partial -- '--passphrase-fd
3'
    refute_output --partial 's3cret'
}

@test "utils/encrypt.sh then utils/decrypt.sh round-trips a file" {
    run --separate-stderr "$UTILS/encrypt.sh" plain.txt --to=plain.txt.gpg
    assert_success
    assert [ -s plain.txt.gpg ]
    run ! cmp -s plain.txt plain.txt.gpg
    run --separate-stderr "$UTILS/decrypt.sh" plain.txt.gpg --to=back.txt
    assert_success
    cmp plain.txt back.txt
}

@test "utils/encrypt.sh tars a directory, keeping its name as the one top-level directory" {
    mkdir -p data/sub && echo a > data/f1 && echo b > data/sub/f2
    run --separate-stderr "$UTILS/encrypt.sh" data --to=data.tar.gpg
    assert_success
    run --separate-stderr "$UTILS/decrypt.sh" data.tar.gpg --to=data.tar
    assert_success
    run tar -tf data.tar
    assert_success
    assert_output --partial 'data/sub/f2'
    assert_equal "$(tar -tf data.tar | cut -d/ -f1 | sort -u)" data
}

@test "utils/decrypt.sh with the wrong passphrase fails with the message and leaves no output" {
    "$UTILS/encrypt.sh" plain.txt --to=plain.gpg
    ARCHIVE_PASSWORD=wrong run --separate-stderr "$UTILS/decrypt.sh" plain.gpg --to=back.txt
    assert_failure 1
    assert_equal "$stderr" "$(printf '%s\n' "Decrypting plain.gpg to $BATS_TEST_TMPDIR/back.txt..." \
        "error: couldn't decrypt plain.gpg (is ARCHIVE_PASSWORD right?)" "Removed the incomplete $BATS_TEST_TMPDIR/back.txt.")"
    assert [ ! -e back.txt ]
}

@test "utils/encrypt.sh and utils/decrypt.sh refuse an existing --to" {
    echo keep > out
    run --separate-stderr "$UTILS/encrypt.sh" plain.txt --to=out
    assert_failure 1
    assert_equal "$stderr" "error: $BATS_TEST_TMPDIR/out already exists"
    "$UTILS/encrypt.sh" plain.txt --to=plain.gpg
    run --separate-stderr "$UTILS/decrypt.sh" plain.gpg --to=out
    assert_failure 1
    assert_equal "$stderr" "error: $BATS_TEST_TMPDIR/out already exists"
    assert_equal "$(cat out)" keep
}

@test "utils/encrypt.sh without ARCHIVE_PASSWORD and without a terminal refuses" {
    unset ARCHIVE_PASSWORD
    # setsid: no controlling terminal, so /dev/tty can't be opened even when bats runs in one.
    run --separate-stderr setsid -w "$UTILS/encrypt.sh" plain.txt --to=plain.gpg < /dev/null
    assert_failure 1
    assert [ ! -e plain.gpg ]
    assert_equal "$stderr" "error: ARCHIVE_PASSWORD must be set (there is no terminal to ask on)"
}

@test "utils/encrypt.sh and utils/decrypt.sh need their arguments" {
    run "$UTILS/encrypt.sh"
    assert_failure
    assert_output --partial Usage:
    run "$UTILS/decrypt.sh" plain.gpg
    assert_failure
    assert_output --partial Usage:
    run --separate-stderr "$UTILS/encrypt.sh" nope --to=x
    assert_failure
    assert_equal "$stderr" "error: no such file or directory: nope"
}

@test "utils/decrypt.sh without ARCHIVE_PASSWORD and without a terminal refuses" {
    "$UTILS/encrypt.sh" plain.txt --to=plain.gpg
    unset ARCHIVE_PASSWORD
    run --separate-stderr setsid -w "$UTILS/decrypt.sh" plain.gpg --to=back.txt < /dev/null
    assert_failure 1
    assert_equal "$stderr" "error: ARCHIVE_PASSWORD must be set (there is no terminal to ask on)"
}

@test "encrypt.sh and decrypt.sh refuse a passphrase of more than one line" {
    for script in encrypt.sh decrypt.sh; do
        ARCHIVE_PASSWORD=$'first\nsecond' run --separate-stderr incontainer "$script" --passphrase-var=ARCHIVE_PASSWORD < plain.txt
        assert_failure 2
        assert_equal "$stderr" "error: ARCHIVE_PASSWORD must be one line"
    done
}

@test "decrypt.sh says what gpg reported when the failure isn't the input's, not 'is the passphrase right'" {
    head -c 200000 /dev/urandom > big.bin
    incontainer encrypt.sh --passphrase-var=ARCHIVE_PASSWORD --output=plain.gpg < big.bin
    # stdout is a full device: the passphrase and file are fine.
    run --separate-stderr docker run -i --rm --entrypoint sh -u "$(id -u):$(id -g)" -e ARCHIVE_PASSWORD \
        -v "$UTILS/lib/in-container:/ic:ro" -v "$BATS_TEST_TMPDIR:/w" -w /w "$MYSQL_CLIENT_IMAGE" \
        -c 'sh /ic/decrypt.sh --passphrase-var=ARCHIVE_PASSWORD plain.gpg > /dev/full'
    assert_failure 1
    assert_equal "$stderr" "error: couldn't decrypt plain.gpg: handle plaintext failed: No space left on device"
}

@test "decrypt.sh gives a reason when gpg stops without a message (its reader closed the pipe)" {
    head -c 2000000 /dev/urandom > big.bin
    incontainer encrypt.sh --passphrase-var=ARCHIVE_PASSWORD --output=big.gpg < big.bin
    # head exits after one byte, so gpg is killed by SIGPIPE or fails to write, depending on timing:
    # either way the line must end with a reason.
    run --separate-stderr docker run -i --rm --entrypoint sh -u "$(id -u):$(id -g)" -e ARCHIVE_PASSWORD \
        -v "$UTILS/lib/in-container:/ic:ro" -v "$BATS_TEST_TMPDIR:/w" -w /w "$MYSQL_CLIENT_IMAGE" \
        -c 'sh /ic/decrypt.sh --passphrase-var=ARCHIVE_PASSWORD big.gpg | head -c 1 >/dev/null; true'
    [[ "$stderr" =~ "error: couldn't decrypt big.gpg: "[^[:space:]] ]]
}
