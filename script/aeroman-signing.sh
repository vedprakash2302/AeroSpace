#!/usr/bin/env bash
# Sourced by install-aeroman.sh and run-fork-app.sh.
#
# Aeroman is signed with a local, self-signed "Aeroman Local Signing" certificate. macOS keeps the Accessibility
# permission across updates as long as every build is signed with the same certificate.
# The certificate lives in a keychain of its own. Its random password is kept in the login keychain, which macOS unlocks
# at login, so that the keychain can be unlocked without asking, also after a restart.

aeroman_keychain="$HOME/Library/Keychains/aeroman-signing.keychain-db"
aeroman_keychain_service="Aeroman Local Signing Keychain"
aeroman_identity_name="Aeroman Local Signing"

# Prints the SHA-1 of the signing identity. Creates the certificate first if there's none yet
aeroman_signing_identity() {
    if ! test -f "$aeroman_keychain"; then
        _aeroman_create_signing_identity >&2
    fi
    local password
    password=$(security find-generic-password -a "$USER" -s "$aeroman_keychain_service" -w)
    security unlock-keychain -p "$password" "$aeroman_keychain"
    security find-identity -p codesigning "$aeroman_keychain" | awk -v name="\"$aeroman_identity_name\"" 'index($0, name) { print $2; exit }'
}

_aeroman_create_signing_identity() {
    echo "Creating the '$aeroman_identity_name' certificate in $aeroman_keychain"
    local password tmp
    password=$(openssl rand -hex 24)
    tmp=$(mktemp -d)
    security add-generic-password -U -a "$USER" -s "$aeroman_keychain_service" -w "$password" -T /usr/bin/security
    security create-keychain -p "$password" "$aeroman_keychain"
    security set-keychain-settings "$aeroman_keychain" # Never locks by itself
    security unlock-keychain -p "$password" "$aeroman_keychain"
    cat > "$tmp/cert.conf" << EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $aeroman_identity_name
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF
    openssl req -x509 -newkey rsa:2048 -nodes -days 7300 -config "$tmp/cert.conf" \
        -keyout "$tmp/key.pem" -out "$tmp/cert.pem" 2> /dev/null
    openssl pkcs12 -export -inkey "$tmp/key.pem" -in "$tmp/cert.pem" -out "$tmp/identity.p12" -passout "pass:$password"
    security import "$tmp/identity.p12" -k "$aeroman_keychain" -P "$password" -T /usr/bin/codesign > /dev/null
    # codesign uses the key without asking
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$aeroman_keychain" > /dev/null
    rm -rf "$tmp"
}
