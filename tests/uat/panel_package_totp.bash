#!/usr/bin/env bash
# shellcheck shell=bash
# RFC 6238 using Bash and OpenSSL. The authenticator key travels through stdin.

panel_totp_at() {
    local key_file="$1" counter="$2" secret padding decoded octet index offset
    local inner='' outer='' message='' digest
    local -a key hash

    secret=$(<"$key_file")
    [[ "$secret" =~ ^[A-Z2-7]+=*$ ]] || return 1
    secret=${secret%%=*}
    printf -v padding '%*s' "$(( (8 - ${#secret} % 8) % 8 ))" ''
    decoded=$(printf '%s%s' "$secret" "${padding// /=}" | base32 --decode | od -An -v -tu1 -w64) || return 1
    read -ra key <<< "$decoded"
    (( ${#key[@]} > 0 && ${#key[@]} <= 64 )) || return 1

    # Compute HMAC-SHA1 without putting the secret in an OpenSSL argument.
    for ((index = 0; index < 64; index++)); do
        printf -v octet '\\x%02x' "$(( ${key[index]:-0} ^ 0x36 ))"
        inner+="$octet"
        printf -v octet '\\x%02x' "$(( ${key[index]:-0} ^ 0x5c ))"
        outer+="$octet"
    done
    for ((index = 56; index >= 0; index -= 8)); do
        printf -v octet '\\x%02x' "$(( (counter >> index) & 0xff ))"
        message+="$octet"
    done
    digest=$(
        {
            printf '%b' "$outer"
            printf '%b' "$inner$message" | openssl dgst -sha1 -binary
        } | openssl dgst -sha1 -binary | od -An -v -tu1 -w20
    ) || return 1
    read -ra hash <<< "$digest"
    (( ${#hash[@]} == 20 )) || return 1
    offset=$(( hash[19] & 0xf ))
    printf '%06d' "$(( (((hash[offset] & 0x7f) << 24) | (hash[offset + 1] << 16) |
        (hash[offset + 2] << 8) | hash[offset + 3]) % 1000000 ))"
}

panel_otp_fresh() {
    local directory="$1" label="$2" previous=0 now counter attempt
    if [[ -f "$directory/$label.counter" ]]; then read -r previous <"$directory/$label.counter"; fi
    for ((attempt = 0; attempt < 35; attempt++)); do
        now=$EPOCHSECONDS
        counter=$((now / 30))
        if (( counter > previous && now % 30 < 27 )); then
            panel_totp_at "$directory/$label.totp" "$counter" >"$directory/$label.otp"
            printf '%s\n' "$counter" >"$directory/$label.counter"
            return 0
        fi
        sleep 1
    done
    printf 'No unused TOTP window became available.\n' >&2
    return 1
}
