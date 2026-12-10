if [ ! -r /etc/ssl/certs/ca-certificates.crt ]; then
    for _eb_local_ca in /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/ca-bundle.pem /etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem; do
        if [ -r "$_eb_local_ca" ]; then
            [ -n "${SSL_CERT_FILE-}" ] || export SSL_CERT_FILE="$_eb_local_ca"
            [ -n "${CARGO_HTTP_CAINFO-}" ] || export CARGO_HTTP_CAINFO="$_eb_local_ca"
            break
        fi
    done
    unset _eb_local_ca
fi
