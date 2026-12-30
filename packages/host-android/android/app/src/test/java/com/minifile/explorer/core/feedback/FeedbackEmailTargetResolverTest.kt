package com.minifile.explorer.core.feedback

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class FeedbackEmailTargetResolverTest {

    private val gmailCompose = ResolvedEmailActivity(
        FeedbackEmailTargetResolver.GMAIL_PACKAGE,
        "com.google.android.gm.ComposeActivityGmailExternal",
    )
    private val gmailSendMultiple = ResolvedEmailActivity(
        FeedbackEmailTargetResolver.GMAIL_PACKAGE,
        "com.google.android.gm.ComposeActivityGmailExternalMulti",
    )
    private val outlookCompose = ResolvedEmailActivity(
        "com.microsoft.office.outlook",
        "com.microsoft.office.outlook.compose.ComposeLauncherActivity",
    )
    private val qqMailCompose = ResolvedEmailActivity(
        "com.tencent.androidqqmail",
        "com.tencent.qqmail.launcher.third.LaunchComposeMail",
    )
    private val aospResolver = ResolvedEmailActivity("android", "com.android.internal.app.ResolverActivity")
    private val oplusResolver = ResolvedEmailActivity("com.oplus.resolver", "com.oplus.resolver.OplusResolverActivity")
    private val intentResolver = ResolvedEmailActivity(
        "com.android.intentresolver",
        "com.android.intentresolver.ChooserActivity",
    )

    private fun payload() = AgentFeedbackBuilder.build(
        recipientEmail = "agent@example.com",
        feedbackText = "Attach screenshot and diagnostic log",
        metadata = FeedbackMetadata(versionName = "1.1.1", versionCode = 10101),
        screenshotName = "screenshot.png",
        title = "Feedback with logs",
    )

    @Test
    fun `system resolvers including AOSP Oplus ColorOS and intentresolver are filtered`() {
        assertTrue(FeedbackEmailTargetResolver.isSystemResolver(aospResolver))
        assertTrue(FeedbackEmailTargetResolver.isSystemResolver(oplusResolver))
        assertTrue(FeedbackEmailTargetResolver.isSystemResolver(intentResolver))
        assertTrue(
            FeedbackEmailTargetResolver.isSystemResolver(
                ResolvedEmailActivity("com.coloros.resolver", "com.coloros.resolver.ResolverActivity"),
            ),
        )
        assertTrue(
            FeedbackEmailTargetResolver.isSystemResolver(
                ResolvedEmailActivity("com.heytap.share", "com.heytap.share.ChooserActivityProxy"),
            ),
        )
        assertTrue(FeedbackEmailTargetResolver.isSystemResolver(ResolvedEmailActivity("", "x")))
        assertFalse(FeedbackEmailTargetResolver.isSystemResolver(gmailCompose))
        assertFalse(FeedbackEmailTargetResolver.isSystemResolver(outlookCompose))
    }

    @Test
    fun `default mailto package ignores resolver and untrusted OEM packages`() {
        val mailto = listOf(gmailCompose, outlookCompose)
        assertNull(FeedbackEmailTargetResolver.defaultEmailPackage(aospResolver, mailto))
        assertNull(FeedbackEmailTargetResolver.defaultEmailPackage(oplusResolver, mailto))
        assertNull(FeedbackEmailTargetResolver.defaultEmailPackage(null, mailto))
        assertNull(
            FeedbackEmailTargetResolver.defaultEmailPackage(
                ResolvedEmailActivity("com.oplus.share", "com.oplus.share.ShareEntry"),
                mailto,
            ),
        )
        val coloros = ResolvedEmailActivity("com.coloros.email", "com.coloros.email.ComposeActivity")
        assertEquals(
            "com.coloros.email",
            FeedbackEmailTargetResolver.defaultEmailPackage(coloros, mailto + coloros),
        )
        assertEquals(
            "com.microsoft.office.outlook",
            FeedbackEmailTargetResolver.defaultEmailPackage(outlookCompose, mailto),
        )
    }

    @Test
    fun `packages ordered default first then Gmail then other mailto handlers deduplicated`() {
        val mailto = listOf(qqMailCompose, aospResolver, outlookCompose, gmailCompose, qqMailCompose)
        assertEquals(
            listOf("com.microsoft.office.outlook", "com.google.android.gm", "com.tencent.androidqqmail"),
            FeedbackEmailTargetResolver.orderEmailPackages(outlookCompose, mailto),
        )
        assertEquals(
            listOf("com.google.android.gm", "com.tencent.androidqqmail", "com.microsoft.office.outlook"),
            FeedbackEmailTargetResolver.orderEmailPackages(oplusResolver, mailto),
        )
        assertEquals(
            listOf("com.google.android.gm", "com.tencent.androidqqmail", "com.microsoft.office.outlook"),
            FeedbackEmailTargetResolver.orderEmailPackages(gmailCompose, mailto),
        )
        assertEquals(
            listOf("com.tencent.androidqqmail"),
            FeedbackEmailTargetResolver.orderEmailPackages(null, listOf(qqMailCompose), includeGmailIfInstalled = false),
        )
    }

    @Test
    fun `send mime candidates do not clamp text plain to image wildcard`() {
        assertEquals(
            listOf("image/jpeg", "image/*", "*/*", "message/rfc822"),
            FeedbackEmailTargetResolver.sendMimeCandidates("image/jpeg"),
        )
        assertEquals(
            listOf("text/plain", "text/*", "*/*", "message/rfc822"),
            FeedbackEmailTargetResolver.sendMimeCandidates("text/plain"),
        )
        assertEquals(
            listOf("*/*", "message/rfc822"),
            FeedbackEmailTargetResolver.sendMimeCandidates("  "),
        )
        assertEquals(
            listOf("*/*", "message/rfc822"),
            FeedbackEmailTargetResolver.sendMultipleMimeCandidates(listOf("image/png", "text/plain")),
        )
        assertEquals(
            listOf("image/*", "*/*", "message/rfc822"),
            FeedbackEmailTargetResolver.sendMultipleMimeCandidates(listOf("image/png", "image/jpeg")),
        )
    }

    @Test
    fun `single txt log attachment resolves ACTION_SEND text plain without probing image wildcard`() {
        val mailto = listOf(gmailCompose)
        val probes = mutableListOf<Triple<String, String, String>>()
        val targets = FeedbackEmailTargetResolver.resolveComposeTargets(
            defaultMailto = gmailCompose,
            mailtoActivities = mailto,
            attachmentMimes = listOf("text/plain"),
        ) { pkg, action, mime ->
            probes += Triple(pkg, action, mime)
            if (pkg == FeedbackEmailTargetResolver.GMAIL_PACKAGE &&
                action == FeedbackEmailTargetResolver.ACTION_SEND &&
                mime == "text/plain"
            ) {
                listOf(gmailCompose)
            } else {
                emptyList()
            }
        }

        assertEquals(
            listOf(
                EmailComposeTarget(
                    packageName = FeedbackEmailTargetResolver.GMAIL_PACKAGE,
                    activityName = gmailCompose.activityName,
                    mimeType = "text/plain",
                    action = FeedbackEmailTargetResolver.ACTION_SEND,
                ),
            ),
            targets,
        )
        assertTrue(probes.none { it.third.startsWith("image/") })
        assertTrue(probes.all { it.second == FeedbackEmailTargetResolver.ACTION_SEND })

        val logUri = "content://com.minifile.explorer.fileprovider/feedback/minifile-android-diag-20261126-090512.txt"
        val spec = FeedbackEmailTargetResolver.buildAttachmentSendSpec(payload(), targets.first(), listOf(logUri))
        assertEquals(FeedbackEmailTargetResolver.ACTION_SEND, spec.action)
        assertEquals("text/plain", spec.mimeType)
        assertEquals(listOf(logUri), spec.streamUris)
        assertEquals(logUri, spec.streamUri)
        assertEquals("feedback_attachment", spec.clipLabel)
        assertTrue(spec.grantReadUriPermission)
        assertFalse(spec.hasSelector)
    }

    @Test
    fun `multiple mixed attachments resolve distinct ACTION_SEND_MULTIPLE activity and skip unsupported package`() {
        val mailto = listOf(outlookCompose, gmailCompose, qqMailCompose, aospResolver)
        val queried = mutableListOf<Triple<String, String, String>>()

        // Outlook (default) supports only ACTION_SEND, NOT ACTION_SEND_MULTIPLE -> skipped!
        // Gmail uses a distinct activity for ACTION_SEND_MULTIPLE.
        val targets = FeedbackEmailTargetResolver.resolveComposeTargets(
            defaultMailto = outlookCompose,
            mailtoActivities = mailto,
            attachmentMimes = listOf("image/jpeg", "text/plain"),
        ) { pkg, action, mime ->
            queried += Triple(pkg, action, mime)
            when {
                pkg == outlookCompose.packageName && action == FeedbackEmailTargetResolver.ACTION_SEND -> listOf(outlookCompose)
                pkg == FeedbackEmailTargetResolver.GMAIL_PACKAGE &&
                    action == FeedbackEmailTargetResolver.ACTION_SEND_MULTIPLE &&
                    mime == "*/*" -> listOf(gmailSendMultiple)
                pkg == qqMailCompose.packageName &&
                    action == FeedbackEmailTargetResolver.ACTION_SEND_MULTIPLE &&
                    mime == "*/*" -> listOf(qqMailCompose)
                else -> emptyList()
            }
        }

        assertEquals(
            listOf(
                EmailComposeTarget(
                    packageName = FeedbackEmailTargetResolver.GMAIL_PACKAGE,
                    activityName = gmailSendMultiple.activityName,
                    mimeType = "*/*",
                    action = FeedbackEmailTargetResolver.ACTION_SEND_MULTIPLE,
                ),
                EmailComposeTarget(
                    packageName = qqMailCompose.packageName,
                    activityName = qqMailCompose.activityName,
                    mimeType = "*/*",
                    action = FeedbackEmailTargetResolver.ACTION_SEND_MULTIPLE,
                ),
            ),
            targets,
        )
        assertTrue(queried.all { it.second == FeedbackEmailTargetResolver.ACTION_SEND_MULTIPLE })
        assertTrue(queried.none { it.first == "android" })

        val uris = listOf(
            "content://com.minifile.explorer.fileprovider/feedback/fb_1_screenshot.jpg",
            "content://com.minifile.explorer.fileprovider/feedback/minifile-android-diag-20261126-090512.txt",
        )
        val p = payload()
        val spec = FeedbackEmailTargetResolver.buildAttachmentSendSpec(p, targets.first(), uris)
        assertEquals(FeedbackEmailTargetResolver.ACTION_SEND_MULTIPLE, spec.action)
        assertEquals(FeedbackEmailTargetResolver.GMAIL_PACKAGE, spec.packageName)
        assertEquals(gmailSendMultiple.activityName, spec.className)
        assertEquals("*/*", spec.mimeType)
        assertEquals(listOf("agent@example.com"), spec.recipients)
        assertEquals(p.subject, spec.subject)
        assertEquals(p.body, spec.text)
        assertEquals(uris, spec.streamUris)
        assertEquals("feedback_attachments", spec.clipLabel)
        assertTrue(spec.grantReadUriPermission)
        assertFalse(spec.hasSelector)
    }

    @Test
    fun `when no email package supports ACTION_SEND_MULTIPLE targets are empty triggering chooser fallback`() {
        val targets = FeedbackEmailTargetResolver.resolveComposeTargets(
            defaultMailto = gmailCompose,
            mailtoActivities = listOf(gmailCompose, outlookCompose),
            attachmentMimes = listOf("image/png", "text/plain"),
        ) { _, action, _ ->
            if (action == FeedbackEmailTargetResolver.ACTION_SEND) listOf(gmailCompose) else emptyList()
        }
        assertTrue(targets.isEmpty())
    }

    @Test
    fun `rfc822 only composer keeps rfc822 type and resolver hits within package are ignored`() {
        val pkg = "com.example.mail"
        val target = FeedbackEmailTargetResolver.findSendActivity(
            packageName = pkg,
            attachmentMime = "image/png",
            mailtoActivities = emptyList(),
        ) { p, action, mime ->
            assertEquals(FeedbackEmailTargetResolver.ACTION_SEND, action)
            when (mime) {
                "image/png" -> listOf(ResolvedEmailActivity(p, "com.example.mail.ResolverActivity"))
                "message/rfc822" -> listOf(
                    ResolvedEmailActivity("other.pkg", "other.Compose"),
                    ResolvedEmailActivity(p, "com.example.mail.Compose"),
                )
                else -> emptyList()
            }
        }
        assertEquals(
            EmailComposeTarget(pkg, "com.example.mail.Compose", "message/rfc822", FeedbackEmailTargetResolver.ACTION_SEND),
            target,
        )
    }

    @Test
    fun `blank activity name falls back to package scoped intent and blank mime to wildcard`() {
        val spec = FeedbackEmailTargetResolver.buildAttachmentSendSpec(
            payload = payload(),
            target = EmailComposeTarget("com.example.mail", "", ""),
            attachmentUri = "content://x/y",
        )
        assertEquals("com.example.mail", spec.packageName)
        assertNull(spec.className)
        assertEquals("*/*", spec.mimeType)
        assertFalse(spec.hasSelector)
    }

    @Test
    fun `manifest queries file_paths and Capacitor feedback plugin satisfy multi-attachment contract`() {
        var root: File? = File(System.getProperty("user.dir") ?: ".").canonicalFile
        while (root != null && !(File(root, "pnpm-workspace.yaml").isFile && File(root, "packages/host-android/android/app").isDirectory)) {
            root = root.parentFile
        }
        val repoRoot = checkNotNull(root) { "Could not locate repository root" }
        val androidMain = File(repoRoot, "packages/host-android/android/app/src/main")
        val manifest = File(androidMain, "AndroidManifest.xml").readText()
        val filePaths = File(androidMain, "res/xml/file_paths.xml").readText()
        val systemPlugin = File(androidMain, "java/com/minifile/explorer/bridge/MiniFileSystemPlugin.kt").readText()
        val feedbackDialog = File(repoRoot, "packages/ui/src/components/FeedbackDialog.tsx").readText()

        assertTrue(manifest.contains("<queries>"))
        assertTrue(manifest.contains("android.intent.action.SENDTO"))
        assertTrue(manifest.contains("android.intent.action.VIEW"))
        assertTrue(manifest.contains("""<data android:scheme="mailto" />"""))
        assertTrue(manifest.contains("android.intent.action.SEND"))
        assertTrue(manifest.contains("android.intent.action.SEND_MULTIPLE"))
        assertTrue(manifest.contains("""<data android:mimeType="image/*" />"""))
        assertTrue(manifest.contains("""<data android:mimeType="text/plain" />"""))
        assertTrue(manifest.contains("""<data android:mimeType="*/*" />"""))
        assertTrue(manifest.contains("""<data android:mimeType="message/rfc822" />"""))
        assertTrue(manifest.contains("""<package android:name="com.google.android.gm" />"""))

        assertTrue(filePaths.contains("""path="feedback/""""))

        assertTrue(systemPlugin.contains("FeedbackEmailTargetResolver.resolveComposeTargets("))
        assertTrue(systemPlugin.contains("context.grantUriPermission(target.packageName, attachmentUri, Intent.FLAG_GRANT_READ_URI_PERMISSION)"))
        assertTrue(systemPlugin.contains("intent.component = ComponentName(packageName, className)"))
        assertTrue(systemPlugin.contains("Intent.ACTION_SEND_MULTIPLE"))
        assertTrue(systemPlugin.contains("putParcelableArrayListExtra(Intent.EXTRA_STREAM, ArrayList(streamUris))"))
        assertTrue(systemPlugin.contains("clip.addItem(ClipData.Item(uris[i]))"))
        assertTrue(feedbackDialog.contains("useState(true)"))
        assertFalse(systemPlugin.contains("selector = Intent(Intent.ACTION_SENDTO"))
        assertFalse(systemPlugin.contains("useMailtoSelector"))
    }
}
