#!/bin/bash
# Sourced by docker/master/ca-bootstrap.sh (both master images) and by
# docker/openvoxdb/bootstrap-certs.sh.  Defines ca_enrol, the one copy of how a
# container gets its CA certificate, CRL, private key and signed certificate
# from the Go CA.  Callers add what is theirs: directory layout, ownership,
# links, and the formats their service wants.

# ca_enrol CA_URL NAME KEY CERT CA_CERT CRL CSR
#   CA_URL   https://host:port of the CA
#   NAME     certificate name to enrol
#   KEY      private key file: kept if present, generated otherwise
#   CERT     signed certificate file: left alone if present
#   CA_CERT  CA certificate file: fetched once, never replaced
#   CRL      CRL file: fetched on every call
#   CSR      where to write the certificate request
# The directories of all five files must exist.  Returns 1, having said on
# stderr what failed and what to do about it, when enrolment cannot finish.
ca_enrol() {
    local ca_url="$1" name="$2" key="$3" cert="$4" ca_cert="$5" crl="$6" csr="$7"

    # ── Wait for the CA ──────────────────────────────────────────────────────────
    echo "Waiting for Go CA..."
    # Up to 150 tries: five minutes while the CA's address refuses connections,
    # longer while it accepts them and does not answer.
    local ca_ready=false waited=${SECONDS}
    for _ in $(seq 1 150); do
        # -k: the CA certificate that would verify this is what we are waiting to fetch.
        if curl -sfk --max-time 5 "${ca_url}/puppet-ca/v1/certificate/ca" > /dev/null 2>&1; then
            ca_ready=true
            break
        fi
        sleep 2
    done
    if ! ${ca_ready}; then
        echo "ERROR: Go CA at ${ca_url} did not answer in 150 tries over $(( SECONDS - waited )) seconds." >&2
        echo "       Check that the CA is running and that this container is pointed at it." >&2
        return 1
    fi
    echo "Go CA is ready."

    # ── CA certificate and CRL ───────────────────────────────────────────────────
    # The CA certificate is the trust anchor, so the first download cannot be
    # verified against anything (-k): it is trusted on first use.  Never fetch
    # it again once it is on disk, so that a later connection cannot swap it;
    # mount a known-good copy at this path to avoid the unverified fetch.
    if [ -s "${ca_cert}" ]; then
        echo "CA cert already present."
    else
        if ! curl -sSfk --max-time 30 "${ca_url}/puppet-ca/v1/certificate/ca" -o "${ca_cert}"; then
            echo "ERROR: Could not download the CA certificate from ${ca_url}/puppet-ca/v1/certificate/ca" >&2
            echo "       to ${ca_cert}." >&2
            return 1
        fi
        echo "CA cert downloaded."
    fi

    if ! curl -sSf --max-time 30 --cacert "${ca_cert}" "${ca_url}/puppet-ca/v1/certificate_revocation_list/ca" \
            -o "${crl}"; then
        echo "ERROR: Could not download the CRL from ${ca_url}/puppet-ca/v1/certificate_revocation_list/ca" >&2
        echo "       to ${crl}." >&2
        return 1
    fi
    echo "CRL downloaded."

    # ── Private key and signed certificate ───────────────────────────────────────
    # A start that timed out waiting for a signature leaves its key behind.  Keep
    # it, and look for the certificate before asking again: the request may
    # have been signed since.
    if [ ! -s "${cert}" ] && [ -s "${key}" ] &&
            curl -sf --max-time 10 --cacert "${ca_cert}" "${ca_url}/puppet-ca/v1/certificate/${name}" \
                -o "${cert}" 2>/dev/null; then
        echo "Signed cert obtained for ${name} (requested by an earlier start)."
    fi

    if [ -s "${cert}" ]; then
        echo "Signed cert present for ${name}, not requesting one."
    else
        local key_kept=true
        if [ ! -s "${key}" ]; then
            key_kept=false
            echo "Generating 4096-bit RSA key for ${name}..."
            if ! openssl genrsa -out "${key}" 4096 2>/dev/null; then
                echo "ERROR: Could not generate a private key at ${key}." >&2
                return 1
            fi
        fi

        echo "Creating CSR..."
        if ! openssl req -new -key "${key}" -subj "/CN=${name}" -out "${csr}"; then
            echo "ERROR: Could not create a certificate request at ${csr} from ${key}." >&2
            return 1
        fi

        echo "Submitting CSR to Go CA..."
        local http_status
        if ! http_status=$(curl -sS --max-time 30 --cacert "${ca_cert}" -o /dev/null -w "%{http_code}" \
                -X PUT \
                -H "Content-Type: text/plain" \
                --data-binary "@${csr}" \
                "${ca_url}/puppet-ca/v1/certificate_request/${name}"); then
            echo "ERROR: Could not submit the CSR to ${ca_url}/puppet-ca/v1/certificate_request/${name}." >&2
            return 1
        fi
        echo "CSR submission HTTP status: ${http_status}"
        case "${http_status}" in
            2*) ;;
            *)
                # The CA refuses a second request for a name whose first is
                # still waiting to be signed.  With a key from an earlier
                # start that is the likely reason, so wait for the signature.
                if ${key_kept}; then
                    echo "The CA did not take the request again: assuming the one an earlier start made is still waiting there."
                else
                    echo "ERROR: Go CA rejected the CSR for ${name} (HTTP ${http_status})." >&2
                    echo "       If the CA still holds a certificate or request for ${name} from an earlier container," >&2
                    echo "       remove it there (DELETE ${ca_url}/puppet-ca/v1/certificate_status/${name}) and restart." >&2
                    return 1
                fi
                ;;
        esac

        echo "Waiting for cert to be signed (autosign should be immediate)..."
        local cert_status=none waited=${SECONDS}
        for _ in $(seq 1 30); do
            # -f keeps an error body out of the certificate file.
            cert_status=$(curl -sf --max-time 10 --cacert "${ca_cert}" -w "%{http_code}" \
                "${ca_url}/puppet-ca/v1/certificate/${name}" -o "${cert}" 2>/dev/null) || true
            if [ -s "${cert}" ]; then
                echo "Signed cert obtained for ${name}."
                break
            fi
            rm -f "${cert}"
            sleep 2
        done

        if [ ! -s "${cert}" ]; then
            echo "ERROR: The CA at ${ca_url} has not signed the request for ${name} after" >&2
            echo "       $(( SECONDS - waited )) seconds (last answer: HTTP ${cert_status:-none})." >&2
            echo "       If the CA does not autosign, sign the request there (POST /puppet-ca/v1/sign with" >&2
            echo "       {\"certnames\":[\"${name}\"]}, using an administrator certificate) and restart this" >&2
            echo "       container: it keeps its key and picks the certificate up." >&2
            case "${http_status}" in
                2*) ;;
                *)
                    echo "       The CA answered this start's own request with HTTP ${http_status}.  If it holds no request" >&2
                    echo "       for ${name} to sign, remove what it does hold for that name" >&2
                    echo "       (DELETE ${ca_url}/puppet-ca/v1/certificate_status/${name}) and restart." >&2
                    ;;
            esac
            return 1
        fi
    fi

    # The CA hands back whatever certificate it holds for this name.  If that was
    # issued to an earlier container's key, the service would fail with an opaque
    # key-mismatch error; say what happened and how to recover instead.
    if [ "$(openssl x509 -in "${cert}" -noout -pubkey)" != "$(openssl pkey -in "${key}" -pubout)" ]; then
        rm -f "${cert}"
        echo "ERROR: The certificate the CA holds for ${name} does not match this container's private key." >&2
        echo "       It was issued to an earlier container.  Remove it on the CA" >&2
        echo "       (DELETE ${ca_url}/puppet-ca/v1/certificate_status/${name}) and restart." >&2
        return 1
    fi
}
