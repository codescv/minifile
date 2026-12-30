package com.minifile.explorer.core.diag

/**
 * Scrubs secrets from diagnostic log lines before they ever touch disk or ring memory (and again on
 * export, as a belt-and-braces pass over files written by older builds). Pure JVM; unified rules
 * shared across all Vibe mobile apps.
 *
 * - Wi-Fi QR payloads: `WIFI:T:WPA;S:ssid;P:<secret>;;` → `P:<redacted>;`
 * - URL embedded credentials: `https://user:pass@host` / `ftp://` / `webdav://` / `ws://` → `user:<redacted>@`
 * - `Authorization: Bearer …` / `Basic …` headers and standalone `Bearer`/`Basic` tokens → `<redacted>`
 * - Password-like keys (JSON `"pass":"…"` or `pass=…` / `password: …`, including prefixed keys such as
 *   `ftp_password`, `x-goog-api-key`, `x-api-key`) and OAuth material (`access_token`, `refresh_token`,
 *   `id_token`, `client_secret`, `api_key`, `apikey`, `pin`) → `<redacted>`
 * - URL query secrets (`?key=`, `&code=`, `&api_key=`, `&access_token=`, etc.) → `<redacted>`
 * - Standalone Google API keys (`AIza...`) → `<redacted>`
 * - Session / announce tokens (`"tok":"…"`, `tok=…`, `token=…`; an escaped `\n` ends the value) → 4-char prefix + `…`
 *
 * Every rule is idempotent (`redact(redact(x)) == redact(x)`), handles both raw multi-line and
 * escaped-`\n` text, and uses unrolled possessive loops to avoid JVM regex `StackOverflowError`
 * on long (4k+ char) secret values.
 */
object DiagnosticLogRedactor {
    const val REDACTED = "<redacted>"
    const val ELLIPSIS = "\u2026"
    const val TOKEN_PREFIX_CHARS = 4

    /** Key names whose values are always fully removed. Optional `foo_` / `foo-` prefixes are allowed. */
    private const val SECRET_KEY =
        "(?:[A-Za-z0-9]+[_-])*(?:pass|password|passwd|pwd|passphrase|psk|secret|client_secret|" +
            "access_token|refresh_token|id_token|api_key|api-key|apikey|" +
            "x_api_key|x-api-key|x_goog_api_key|x-goog-api-key|pin|" +
            "scnt|x-apple-id-session-id|x_apple_id_session_id|" +
            "x-apple-session-token|x_apple_session_token|" +
            "x-apple-twosv-trust-token|x_apple_twosv_trust_token|" +
            "x-apple-auth-attributes|x_apple_auth_attributes|" +
            "dswebauthtoken|trusttoken|session_token|session_id|" +
            "securitycode|wrapping_key|wrappingkey|receipt|cookie|set-cookie)"

    /** Unrolled possessive JSON string body: avoids recursive backtracking on 4k+ char values. */
    private const val JSON_STRING_BODY = """[^"\\]*+(?:\\.[^"\\]*+)*+"""

    /** Unrolled possessive single-quoted string body: avoids recursive backtracking on 4k+ char values. */
    private const val SINGLE_QUOTED_BODY = """[^'\\]*+(?:\\.[^'\\]*+)*+"""

    /** Unrolled possessive Wi-Fi field value: avoids recursive backtracking on 4k+ char values. */
    private const val WIFI_FIELD_BODY = """[^;\\]*+(?:\\.[^;\\]*+)*+"""

    /**
     * Unquoted value: stops at whitespace / `&;,"'()}]` and at an escaped newline (`\n`, as produced by
     * [DiagnosticLogger.formatLine]) while still covering other backslashes inside a password.
     */
    private const val VALUE =
        """(?=(?:(?!\\n)[^\s&;,"'()}\]]))[^\s&;,"'()}\]\\]*+(?:\\(?!n)[^\s&;,"'()}\]\\]*+)*+"""

    private const val URL_PASS_VALUE =
        """(?=(?:(?!\\n)[^/\s@]))[^/\s@\\]*+(?:\\(?!n)[^/\s@\\]*+)*+"""

    /** Key names whose values are truncated to a short prefix. Not preceded by `_` (so not `access_token`). */
    private const val TOKEN_KEY = "(?:tok|token)"

    private val wifiPassword = Regex(
        """(WIFI:(?:[A-Za-z]{1,8}:$WIFI_FIELD_BODY;)*?P:)$WIFI_FIELD_BODY""",
        RegexOption.IGNORE_CASE,
    )

    private val urlCredentials = Regex(
        """(?:(?<=\\n)|\b)(https?|ftps?|webdavs?|wss?)://([^/\s:@]+):($URL_PASS_VALUE)@""",
        RegexOption.IGNORE_CASE,
    )

    private val icloudContentUrl = Regex(
        """(https?://[A-Za-z0-9.-]+\.icloud-content\.com(?:\.cn)?(?::\d+)?)(?!/(?:$REDACTED_LITERAL)(?=[\s"',}\])]|\\n|$))(/(?:[^\s"',)}\\]|\}(?=[^\s"',)\\])|\\(?!n))*+)""",
        RegexOption.IGNORE_CASE,
    )

    private val authHeader = Regex(
        """(?:(?<=\\n)|\b)(Authorization\s*:\s*)(Bearer|Basic)\s+(?!$REDACTED_LITERAL)$VALUE""",
        RegexOption.IGNORE_CASE,
    )

    private val cookieHeaderLine = Regex(
        """(?:(?<=\\n)|(?<=\n)|^|\b)((?:Set-)?Cookie\s*:\s*)((?:(?!\\n)[^\r\n])*+)""",
        RegexOption.IGNORE_CASE,
    )

    private val appleNamedCookies = Regex(
        """(?:(?<=\\n)|(?<![A-Za-z0-9_-]))(X-APPLE-WEBAUTH-[A-Z0-9_-]+|X_APPLE_[A-Z0-9_-]+|DES[0-9a-fA-F]{8,}|acn01|aasp(?:_[A-Za-z0-9_-]+)?)(=)(?!$REDACTED_LITERAL)("$JSON_STRING_BODY"|[^;\s"',}\\]*+(?:\\(?!n)[^;\s"',}\\]*+)*+)""",
        RegexOption.IGNORE_CASE,
    )

    private val jsonTrustTokensArray = Regex(
        """("trustTokens"\s*:\s*)\[([^\]]*+)\]""",
        RegexOption.IGNORE_CASE,
    )

    private val jsonSecurityCodeObj = Regex(
        """("securityCode"\s*:\s*\{\s*"code"\s*:\s*)"$JSON_STRING_BODY"(\s*\})""",
        RegexOption.IGNORE_CASE,
    )

    private val jsonSrpField = Regex(
        """("(?:m1|m2|salt|a|b)"\s*:\s*)"($JSON_STRING_BODY)"""",
        RegexOption.IGNORE_CASE,
    )

    private val jsonSecret = Regex(
        """("$SECRET_KEY"\s*:\s*)"$JSON_STRING_BODY"""",
        RegexOption.IGNORE_CASE,
    )

    private val querySecret = Regex(
        """(?<=[?&])(key|api_key|api-key|apikey|access_token|refresh_token|id_token|client_secret|password|passwd|pwd|secret|code)(\s*=\s*)(?!$REDACTED_LITERAL)$VALUE""",
        RegexOption.IGNORE_CASE,
    )

    private val kvSecretDoubleQuoted = Regex(
        """(?:(?<=\\n)|(?<![A-Za-z0-9_"-]))($SECRET_KEY)(\s*[=:]\s*)"$JSON_STRING_BODY"""",
        RegexOption.IGNORE_CASE,
    )

    private val kvSecretSingleQuoted = Regex(
        """(?:(?<=\\n)|(?<![A-Za-z0-9_-]))($SECRET_KEY)(\s*[=:]\s*)'$SINGLE_QUOTED_BODY'""",
        RegexOption.IGNORE_CASE,
    )

    private val kvSecret = Regex(
        """(?:(?<=\\n)|(?<![A-Za-z0-9_-]))($SECRET_KEY)(\s*[=:]\s*)(?!$REDACTED_LITERAL)$VALUE""",
        RegexOption.IGNORE_CASE,
    )

    private val authScheme = Regex(
        """(?:(?<=\\n)|\b)(Bearer|Basic)\s+(?!$REDACTED_LITERAL)[A-Za-z0-9._~+/=-]{8,}""",
        RegexOption.IGNORE_CASE,
    )

    private val googleApiKey = Regex(
        """(?:(?<=\\n)|(?<![A-Za-z0-9_-]))AIza[0-9A-Za-z_-]{20,}""",
    )

    private val jsonToken = Regex(
        """("$TOKEN_KEY"\s*:\s*)"($JSON_STRING_BODY)"""",
        RegexOption.IGNORE_CASE,
    )

    private val kvTokenDoubleQuoted = Regex(
        """(?:(?<=\\n)|(?<![A-Za-z0-9_"\-]))($TOKEN_KEY)(\s*=\s*)"($JSON_STRING_BODY)"""",
        RegexOption.IGNORE_CASE,
    )

    private val kvTokenSingleQuoted = Regex(
        """(?:(?<=\\n)|(?<![A-Za-z0-9_\-]))($TOKEN_KEY)(\s*=\s*)'($SINGLE_QUOTED_BODY)'""",
        RegexOption.IGNORE_CASE,
    )

    private val kvToken = Regex(
        """(?:(?<=\\n)|(?<![A-Za-z0-9_\-]))($TOKEN_KEY)(\s*=\s*)($VALUE)""",
        RegexOption.IGNORE_CASE,
    )

    fun redact(input: String): String {
        if (input.isEmpty()) return input
        var s = input
        s = wifiPassword.replace(s) { m -> m.groupValues[1] + REDACTED }
        s = urlCredentials.replace(s) { m -> "${m.groupValues[1]}://${m.groupValues[2]}:$REDACTED@" }
        s = icloudContentUrl.replace(s) { m -> "${m.groupValues[1]}/$REDACTED" }
        s = authHeader.replace(s) { m -> "${m.groupValues[1]}${m.groupValues[2]} $REDACTED" }
        s = cookieHeaderLine.replace(s) { m ->
            val prefix = m.groupValues[1]
            val body = m.groupValues[2]
            prefix + redactCookieHeaderBody(isSetCookie = prefix.startsWith("Set-", ignoreCase = true), body = body)
        }
        s = appleNamedCookies.replace(s) { m ->
            val v = m.groupValues[3]
            if (v.isEmpty()) m.value else "${m.groupValues[1]}${m.groupValues[2]}$REDACTED"
        }
        s = jsonTrustTokensArray.replace(s) { m ->
            val inside = m.groupValues[2].trim()
            if (inside.isEmpty()) m.value else "${m.groupValues[1]}[\"$REDACTED\"]"
        }
        s = jsonSecurityCodeObj.replace(s) { m -> "${m.groupValues[1]}\"$REDACTED\"${m.groupValues[2]}" }
        s = jsonSrpField.replace(s) { m ->
            val v = m.groupValues[2]
            if (v.length >= 16 && v != REDACTED) "${m.groupValues[1]}\"$REDACTED\"" else m.value
        }
        s = jsonSecret.replace(s) { m -> m.groupValues[1] + "\"" + REDACTED + "\"" }
        s = querySecret.replace(s) { m -> m.groupValues[1] + m.groupValues[2] + REDACTED }
        s = kvSecretDoubleQuoted.replace(s) { m -> m.groupValues[1] + m.groupValues[2] + "\"" + REDACTED + "\"" }
        s = kvSecretSingleQuoted.replace(s) { m -> m.groupValues[1] + m.groupValues[2] + "'" + REDACTED + "'" }
        s = kvSecret.replace(s) { m -> m.groupValues[1] + m.groupValues[2] + REDACTED }
        s = authScheme.replace(s) { m -> m.groupValues[1] + " " + REDACTED }
        s = googleApiKey.replace(s, REDACTED)
        s = jsonToken.replace(s) { m -> m.groupValues[1] + "\"" + tokenPrefix(m.groupValues[2]) + "\"" }
        s = kvTokenDoubleQuoted.replace(s) { m -> m.groupValues[1] + m.groupValues[2] + "\"" + tokenPrefix(m.groupValues[3]) + "\"" }
        s = kvTokenSingleQuoted.replace(s) { m -> m.groupValues[1] + m.groupValues[2] + "'" + tokenPrefix(m.groupValues[3]) + "'" }
        s = kvToken.replace(s) { m -> m.groupValues[1] + m.groupValues[2] + tokenPrefix(m.groupValues[3]) }
        return s
    }

    private fun redactCookieHeaderBody(isSetCookie: Boolean, body: String): String {
        if (body.isBlank() || body.trim().equals(REDACTED, ignoreCase = true)) return body
        val parts = body.split(';')
        val out = ArrayList<String>(parts.size)
        for ((idx, rawPart) in parts.withIndex()) {
            val eq = rawPart.indexOf('=')
            if (isSetCookie && idx > 0) {
                // Keep Set-Cookie attributes (Path, Domain, Max-Age, Expires, SameSite, Secure, HttpOnly)
                out.add(rawPart)
            } else if (eq >= 0) {
                val name = rawPart.substring(0, eq)
                val value = rawPart.substring(eq + 1)
                if (value.isBlank() || value.trim().equals(REDACTED, ignoreCase = true)) {
                    out.add(rawPart)
                } else {
                    out.add("$name=$REDACTED")
                }
            } else {
                out.add(rawPart)
            }
        }
        return out.joinToString(";")
    }

    /**
     * `abcdef123` → `abcd…`; values of ≤4 chars collapse to `…` (a 4-char prefix would be the whole token);
     * empty stays empty. Already-truncated values (`abcd…`) are returned unchanged.
     */
    fun tokenPrefix(token: String?): String {
        if (token.isNullOrEmpty()) return ""
        if (token.equals(REDACTED, ignoreCase = true)) return token
        if (token.endsWith(ELLIPSIS) && token.length <= TOKEN_PREFIX_CHARS + ELLIPSIS.length) return token
        if (token.length <= TOKEN_PREFIX_CHARS) return ELLIPSIS
        return token.take(TOKEN_PREFIX_CHARS) + ELLIPSIS
    }
}

/** Regex-escaped `<redacted>` used in negative look-aheads so redaction stays idempotent. */
private const val REDACTED_LITERAL = "<redacted>"
