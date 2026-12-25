package com.minifile.explorer.core.diag

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class DiagnosticLogRedactorTest {

    private fun r(s: String) = DiagnosticLogRedactor.redact(s)

    @Test
    fun wifiQrPasswordIsRedactedAndOtherFieldsKept() {
        assertEquals("WIFI:T:WPA;S:AndroidShare_1234;P:<redacted>;;", r("WIFI:T:WPA;S:AndroidShare_1234;P:hunter2pass;;"))
        // P first, escaped `;` inside the passphrase, lowercase prefix.
        assertEquals("WIFI:P:<redacted>;T:SAE;S:x;;", r("WIFI:P:se\\;cr\\:et;T:SAE;S:x;;"))
        assertEquals("qr=wifi:S:My\\;Net;T:WPA;P:<redacted>;H:false;;", r("qr=wifi:S:My\\;Net;T:WPA;P:abc;H:false;;"))
        // SSID that merely contains "P:" is not treated as the password field.
        assertEquals("WIFI:S:AP:1;P:<redacted>;;", r("WIFI:S:AP:1;P:zzz;;"))
    }

    @Test
    fun jsonAndKeyValuePasswordsAreRedacted() {
        assertEquals("""{"t":"hotspot","ssid":"S","pass":"<redacted>","sec":"wpa2"}""",
            r("""{"t":"hotspot","ssid":"S","pass":"p@ss \"w0rd\"","sec":"wpa2"}"""))
        assertEquals("""{"password" : "<redacted>"}""", r("""{"password" : "abc"}"""))
        assertEquals("ssid=X pass=<redacted> sec=wpa2", r("ssid=X pass=Secret123 sec=wpa2"))
        assertEquals("Hotspot(ssid=X, pass=<redacted>, sec=wpa2)", r("Hotspot(ssid=X, pass=Secret123, sec=wpa2)"))
        assertEquals("ftp_password=<redacted>&user=a", r("ftp_password=xyz&user=a"))
        assertEquals("password: <redacted>", r("password: hunter2"))
        assertEquals("pin=<redacted> pinned=true", r("pin=4321 pinned=true"))
        // An escaped newline ends the secret value; other backslashes inside a password stay covered.
        assertEquals("pass=<redacted>\\nnext line", r("pass=abc\\nnext line"))
        assertEquals("pass=<redacted> x", r("pass=a\\b\\c x"))
        // Not a secret key: `bypass=` / `passive=` must stay untouched.
        assertEquals("bypass=1 passive=true sec=wpa3", r("bypass=1 passive=true sec=wpa3"))
    }

    @Test
    fun oauthMaterialAndBearerAreRedacted() {
        assertEquals("Authorization: Bearer <redacted>", r("Authorization: Bearer abcdefgh12345.xyz-_"))
        assertEquals("""{"access_token":"<redacted>","refresh_token":"<redacted>","expires_in":3599}""",
            r("""{"access_token":"tok_aaaaaaaa","refresh_token":"rt_bbbbbbbb","expires_in":3599}"""))
        assertEquals("access_token=<redacted>&refresh_token=<redacted>&client_secret=<redacted>",
            r("access_token=AAAA1111&refresh_token=BBBB2222&client_secret=CCCC3333"))
        // Prose "Basic auth" is not a credential.
        assertEquals("Basic auth disabled", r("Basic auth disabled"))
    }

    @Test
    fun sessionTokensAreTruncatedToFourCharPrefix() {
        val tok = "0123456789abcdef0123456789abcdef"
        assertEquals("""{"t":"hello","tok":"0123…","lan":[]}""", r("""{"t":"hello","tok":"$tok","lan":[]}"""))
        assertEquals("POST /api/peer/announce?tok=0123…&port=8080&id=x", r("POST /api/peer/announce?tok=$tok&port=8080&id=x"))
        assertEquals("gate arm session tok=0123… ttlMs=600000", r("gate arm session tok=$tok ttlMs=600000"))
        assertEquals("token=abcd…", r("token=abcdefgh"))
        assertEquals("tok=…", r("tok=abc"))
        assertEquals("tok=", r("tok="))
        // `access_token` is fully redacted, not prefix-truncated.
        assertEquals("access_token=<redacted>", r("access_token=abcdefgh"))
        assertFalse(r("tok=$tok").contains(tok))
        // An escaped newline (`\\n` in a single-line entry) or `)` ends the token value.
        assertEquals("tok=0123…\\nnext line", r("tok=$tok\\nnext line"))
        assertEquals("Hello(id=x, tok=0123…)", r("Hello(id=x, tok=$tok)"))
    }

    @Test
    fun urlCredentialsHeadersQueryAndStandaloneApiKeysAreRedacted() {
        assertEquals(
            "https://alice:<redacted>@dav.example.org/files?key=<redacted>&code=<redacted>&page=1",
            r("https://alice:Secret99!@dav.example.org/files?key=mySecretKey&code=oauthCode123&page=1"),
        )
        assertEquals(
            "ftp://bob:<redacted>@files.example.net/dir webdavs://u:<redacted>@dav.example.org/x wss://c:<redacted>@relay.example.net/s",
            r("ftp://bob:ftpPass1@files.example.net/dir webdavs://u:wdPass2@dav.example.org/x wss://c:wsPass3@relay.example.net/s"),
        )
        assertEquals(
            "Authorization: Bearer <redacted> Authorization: Basic <redacted>",
            r("Authorization: Bearer short1 Authorization: Basic dXNlcjpwYXNz"),
        )
        assertEquals(
            "x-goog-api-key: <redacted> x-api-key: <redacted>",
            r("x-goog-api-key: gkSecret123 x-api-key: akSecret456"),
        )
        val syntheticKey = "AI" + "za" + "0123456789abcdefghij0123456789abcde"
        assertEquals("err <redacted> end", r("err $syntheticKey end"))
        assertFalse(r("key=$syntheticKey").contains(syntheticKey))
        // Generic non-query `key=` / `code=` remain untouched.
        assertEquals("key=local_1 code=200", r("key=local_1 code=200"))
    }

    @Test
    fun redactionIsIdempotent() {
        val syntheticKey = "AI" + "za" + "ABCDEFGHIJ0123456789klmnopqrstuvwx"
        val samples = listOf(
            "WIFI:T:WPA;S:s;P:secret;;",
            "https://alice:pw123@dav.example.org/p?key=k99&code=c88&tok=0123456789",
            "Authorization: Bearer short1 Authorization: Basic dXNlcjpwYXNz",
            """{"pass":"x","api_key":"y","x_goog_api_key":"z","tok":"0123456789"}""",
            "tok=0123456789 pass=abc x-goog-api-key: s1 x-api-key: s2 Authorization: Bearer abcdefghijkl $syntheticKey",
            "access_token=xxxxxxxxxx token=yyyyyyyyyy",
        )
        for (s in samples) {
            val once = r(s)
            assertEquals(once, r(once))
        }
    }

    @Test
    fun tokenPrefixEdgeCases() {
        assertEquals("", DiagnosticLogRedactor.tokenPrefix(null))
        assertEquals("", DiagnosticLogRedactor.tokenPrefix(""))
        assertEquals("…", DiagnosticLogRedactor.tokenPrefix("abcd"))
        assertEquals("abcd…", DiagnosticLogRedactor.tokenPrefix("abcde"))
        assertEquals("abcd…", DiagnosticLogRedactor.tokenPrefix("abcd…"))
    }

    @Test
    fun plainDiagnosticTextIsUntouched() {
        val s = "send begin -> 192.168.49.1:8080 files=2 bytes=1048576 os=ios timeoutMs=20000"
        assertEquals(s, r(s))
        assertTrue(r("").isEmpty())
    }

    @Test
    fun multilineAndEscapedNewlineSecretsAtLineStartAreRedactedAcrossAllClasses() {
        val syntheticKey = "AI" + "za" + "SyMultiLineTestKey0123456789abcdefg"
        val cases = listOf(
            "err\npassword=nlPw" to "err\npassword=<redacted>",
            "err\nBearer abcdefghijkl" to "err\nBearer <redacted>",
            "err\nBasic dXNlcjpwYXNz" to "err\nBasic <redacted>",
            "err\nAuthorization: Bearer short1" to "err\nAuthorization: Bearer <redacted>",
            "err\ntoken=nlTok12345" to "err\ntoken=nlTo…",
            "err\nhttps://u:pw@dav.example.org/x" to "err\nhttps://u:<redacted>@dav.example.org/x",
            "err\n$syntheticKey" to "err\n<redacted>",
        )
        for ((input, expected) in cases) {
            assertEquals("Raw multiline leak on: $input", expected, r(input))
            assertEquals("Idempotency failed on: $input", expected, r(expected))

            val escapedIn = input.replace("\n", "\\n")
            val escapedExpected = expected.replace("\n", "\\n")
            assertEquals("Escaped-newline leak on: $escapedIn", escapedExpected, r(escapedIn))
            assertEquals("Escaped-newline idempotency failed on: $escapedIn", escapedExpected, r(escapedExpected))
        }
    }

    @Test
    fun long5000CharJsonWifiAndKvSecretsRedactWithoutStackOverflow() {
        val big = "s".repeat(5_000)
        assertEquals("""{"password":"<redacted>"}""", r("""{"password":"$big"}"""))
        assertEquals("WIFI:T:WPA;S:Net;P:<redacted>;;", r("WIFI:T:WPA;S:Net;P:$big;;"))
        assertEquals("""{"token":"ssss…"}""", r("""{"token":"$big"}"""))
        assertEquals("password=<redacted> ok", r("password=$big ok"))
        assertEquals("""password="<redacted>" api_key='<redacted>' secret: '<redacted>' token='0123…'""",
            r("""password="hunter2" api_key='AKEY9999' secret: 'abc123' token='0123456789'"""))
    }

    @Test
    fun appleNamedCookiesAreRedactedAfterLiteralAndEscapedNewlinesWithoutFalsePositives() {
        val cases = listOf(
            "err\nX-APPLE-WEBAUTH-TOKEN=FAKE-APPLE-TOKEN-123\nsafe_tail" to
                "err\nX-APPLE-WEBAUTH-TOKEN=<redacted>\nsafe_tail",
            "err\nX-APPLE-WEBAUTH-PCS-Documents=\"v=2:t=FAKE-QUOTED\"\nsafe_tail" to
                "err\nX-APPLE-WEBAUTH-PCS-Documents=<redacted>\nsafe_tail",
            "err\nX_APPLE_WEB_KB-123=FAKE-KB-VAL\nsafe_tail" to
                "err\nX_APPLE_WEB_KB-123=<redacted>\nsafe_tail",
            "err\nDES0123456789abcdef=FAKE-DES-VAL\nsafe_tail" to
                "err\nDES0123456789abcdef=<redacted>\nsafe_tail",
            "err\nacn01=FAKE-ACN-VAL\nsafe_tail" to
                "err\nacn01=<redacted>\nsafe_tail",
            "err\naasp=FAKE-AASP-BARE\nsafe_tail" to
                "err\naasp=<redacted>\nsafe_tail",
            "err\naasp_zone1=FAKE-AASP-VAL\nsafe_tail" to
                "err\naasp_zone1=<redacted>\nsafe_tail",
        )
        for ((input, expected) in cases) {
            assertEquals("Raw newline Apple cookie leak on: $input", expected, r(input))
            assertEquals("Raw newline idempotency failed on: $input", expected, r(expected))

            val escapedIn = input.replace("\n", "\\n")
            val escapedExpected = expected.replace("\n", "\\n")
            assertEquals("Escaped-newline Apple cookie leak on: $escapedIn", escapedExpected, r(escapedIn))
            assertEquals("Escaped-newline idempotency failed on: $escapedIn", escapedExpected, r(escapedExpected))
        }

        // Embedded identifier prefixes must not false-positive, and pre-redacted <REDACTED> stays intact.
        assertEquals("myaasp=1 foo-acn01=2", r("myaasp=1 foo-acn01=2"))
        assertEquals(
            "X-APPLE-WEBAUTH-TOKEN=<REDACTED>\\ntoken=<REDACTED>\\nhttps://cvws.icloud-content.com/<REDACTED>",
            r("X-APPLE-WEBAUTH-TOKEN=<REDACTED>\\ntoken=<REDACTED>\\nhttps://cvws.icloud-content.com/<REDACTED>"),
        )
    }
}
