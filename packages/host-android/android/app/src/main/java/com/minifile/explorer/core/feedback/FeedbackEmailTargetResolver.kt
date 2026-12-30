package com.minifile.explorer.core.feedback

/**
 * Pure-JVM view of an Android `ResolveInfo.activityInfo` (`packageName` + activity class `name`).
 */
data class ResolvedEmailActivity(
    val packageName: String,
    val activityName: String,
)

/** An email client's explicit `ACTION_SEND` or `ACTION_SEND_MULTIPLE` compose activity. */
data class EmailComposeTarget(
    val packageName: String,
    val activityName: String,
    val mimeType: String,
    val action: String = FeedbackEmailTargetResolver.ACTION_SEND,
)

/**
 * Pure-JVM description of the explicit `ACTION_SEND` / `ACTION_SEND_MULTIPLE` intent used to open
 * an email client's compose page with 1 or more attachments. `ToolsScreen.launchFeedbackEmailIntent`
 * maps this 1:1 onto an `android.content.Intent`.
 *
 * Invariant: [hasSelector] is always `false`. A `selector` (`ACTION_SENDTO mailto:`) on a typed
 * `ACTION_SEND` / `ACTION_SEND_MULTIPLE` intent causes Android 15–17 intent-filter enforcement to
 * reject the launch or OEM resolvers to hijack it into a generic share sheet.
 */
data class FeedbackSendIntentSpec(
    val action: String,
    val packageName: String,
    val className: String?,
    val mimeType: String,
    val recipients: List<String>,
    val subject: String,
    val text: String,
    val streamUris: List<String>,
    val clipLabel: String,
    val grantReadUriPermission: Boolean,
    val hasSelector: Boolean,
) {
    /** Single-attachment convenience accessor. */
    val streamUri: String
        get() = streamUris.firstOrNull().orEmpty()
}

/**
 * Resolves installed email clients' compose activities so feedback emails with 1 attachment
 * (`ACTION_SEND`) or 2+ attachments (`ACTION_SEND_MULTIPLE`) launch the email app's compose page
 * directly (explicit `ComponentName`, no selector) instead of the system share sheet.
 */
object FeedbackEmailTargetResolver {
    const val ACTION_SEND = "android.intent.action.SEND"
    const val ACTION_SEND_MULTIPLE = "android.intent.action.SEND_MULTIPLE"
    const val GMAIL_PACKAGE = "com.google.android.gm"
    const val DEFAULT_IMAGE_MIME = "image/*"
    const val TEXT_PLAIN_MIME = "text/plain"
    const val WILDCARD_MIME = "*/*"
    const val RFC822_MIME = "message/rfc822"
    const val CLIP_LABEL = "feedback_attachment"
    const val CLIP_LABEL_MULTIPLE = "feedback_attachments"

    private val RESOLVER_PACKAGES = setOf(
        "android",
        "com.android.intentresolver",
        "com.google.android.intentresolver",
        "com.android.internal.app",
        "com.android.systemui",
        "com.oplus.resolver",
        "com.coloros.resolver",
        "com.heytap.resolver",
        "com.oneplus.resolver",
        "com.miui.resolver",
        "com.huawei.android.internal.app",
    )

    private val OEM_SYSTEM_PREFIXES = listOf(
        "com.android.internal.app",
        "com.oplus.",
        "com.coloros.",
        "com.heytap.",
    )

    private val RESOLVER_ACTIVITY_MARKERS = listOf("ResolverActivity", "ChooserActivity")

    fun isSystemResolver(activity: ResolvedEmailActivity): Boolean {
        val pkg = activity.packageName.trim()
        if (pkg.isEmpty()) return true
        if (pkg in RESOLVER_PACKAGES) return true
        if (pkg.endsWith(".resolver") || pkg.endsWith(".intentresolver")) return true
        val name = activity.activityName
        if (name.startsWith("com.android.internal.app.")) return true
        return RESOLVER_ACTIVITY_MARKERS.any { name.contains(it) }
    }

    private fun isOemSystemPackage(pkg: String): Boolean =
        OEM_SYSTEM_PREFIXES.any { pkg == it.trimEnd('.') || pkg.startsWith(it) }

    fun defaultEmailPackage(
        defaultMailto: ResolvedEmailActivity?,
        mailtoActivities: List<ResolvedEmailActivity>,
    ): String? {
        val candidate = defaultMailto ?: return null
        if (isSystemResolver(candidate)) return null
        val pkg = candidate.packageName.trim()
        if (isOemSystemPackage(pkg)) {
            val isRealHandler = mailtoActivities.any { it.packageName == pkg && !isSystemResolver(it) }
            if (!isRealHandler) return null
        }
        return pkg
    }

    fun orderEmailPackages(
        defaultMailto: ResolvedEmailActivity?,
        mailtoActivities: List<ResolvedEmailActivity>,
        includeGmailIfInstalled: Boolean = true,
    ): List<String> {
        val ordered = LinkedHashSet<String>()
        defaultEmailPackage(defaultMailto, mailtoActivities)?.let { ordered += it }
        val discovered = mailtoActivities
            .filterNot { isSystemResolver(it) }
            .map { it.packageName.trim() }
            .filter { it.isNotEmpty() }
        if (GMAIL_PACKAGE in discovered || includeGmailIfInstalled) {
            ordered += GMAIL_PACKAGE
        }
        ordered += discovered
        return ordered.toList()
    }

    /**
     * `ACTION_SEND` MIME candidates: primary, type-wildcard (when concrete subtype), wildcard, rfc822.
     * Never clamps non-image attachments (such as `text/plain` logs) to image wildcard.
     */
    fun sendMimeCandidates(attachmentMime: String?): List<String> {
        val primary = attachmentMime?.trim().orEmpty().ifBlank { WILDCARD_MIME }
        val slash = primary.indexOf('/')
        val typeWildcard = if (slash > 0 && primary.substring(slash + 1) != "*") {
            "${primary.substring(0, slash)}/*"
        } else {
            null
        }
        return listOfNotNull(primary, typeWildcard, WILDCARD_MIME, RFC822_MIME).distinct()
    }

    fun commonMimeType(attachmentMimes: List<String>): String {
        val cleaned = attachmentMimes.map { it.trim() }.filter { it.isNotEmpty() }
        if (cleaned.isEmpty()) return WILDCARD_MIME
        val distinctLower = cleaned.map { it.lowercase() }.distinct()
        if (distinctLower.size == 1) return distinctLower.first()
        val topTypes = distinctLower.mapNotNull { m ->
            val slash = m.indexOf('/')
            if (slash > 0) m.substring(0, slash) else null
        }.distinct()
        return if (topTypes.size == 1 && topTypes.first() != "*") "${topTypes.first()}/*" else WILDCARD_MIME
    }

    fun sendMultipleMimeCandidates(attachmentMimes: List<String>): List<String> {
        val common = commonMimeType(attachmentMimes)
        return listOf(common, WILDCARD_MIME, RFC822_MIME).distinct()
    }

    /**
     * Finds [packageName]'s compose activity for 1 (`ACTION_SEND`) or 2+ (`ACTION_SEND_MULTIPLE`)
     * attachments. [querySend] takes `(packageName, action, mimeType)` so `ACTION_SEND` and
     * `ACTION_SEND_MULTIPLE` resolve independently.
     */
    fun findSendActivity(
        packageName: String,
        attachmentMimes: List<String>,
        mailtoActivities: List<ResolvedEmailActivity>,
        querySend: (packageName: String, action: String, mimeType: String) -> List<ResolvedEmailActivity>,
    ): EmailComposeTarget? {
        val isMultiple = attachmentMimes.size >= 2
        val action = if (isMultiple) ACTION_SEND_MULTIPLE else ACTION_SEND
        val candidates = if (isMultiple) {
            sendMultipleMimeCandidates(attachmentMimes)
        } else {
            sendMimeCandidates(attachmentMimes.firstOrNull())
        }
        val primaryMime = candidates.first()
        val mailtoNames = mailtoActivities
            .filter { it.packageName == packageName }
            .map { it.activityName }
            .toSet()

        for (mime in candidates) {
            val matches = querySend(packageName, action, mime)
                .filter { it.packageName == packageName && !isSystemResolver(it) && it.activityName.isNotBlank() }
            if (matches.isEmpty()) continue
            val best = matches.firstOrNull { it.activityName in mailtoNames } ?: matches.first()
            return EmailComposeTarget(
                packageName = packageName,
                activityName = best.activityName,
                mimeType = if (mime == RFC822_MIME) mime else primaryMime,
                action = action,
            )
        }
        return null
    }

    fun findSendActivity(
        packageName: String,
        attachmentMime: String?,
        mailtoActivities: List<ResolvedEmailActivity>,
        querySend: (packageName: String, action: String, mimeType: String) -> List<ResolvedEmailActivity>,
    ): EmailComposeTarget? = findSendActivity(
        packageName = packageName,
        attachmentMimes = listOfNotNull(attachmentMime),
        mailtoActivities = mailtoActivities,
        querySend = querySend,
    )

    fun resolveComposeTargets(
        defaultMailto: ResolvedEmailActivity?,
        mailtoActivities: List<ResolvedEmailActivity>,
        attachmentMimes: List<String>,
        querySend: (packageName: String, action: String, mimeType: String) -> List<ResolvedEmailActivity>,
    ): List<EmailComposeTarget> =
        orderEmailPackages(defaultMailto, mailtoActivities)
            .mapNotNull { pkg -> findSendActivity(pkg, attachmentMimes, mailtoActivities, querySend) }

    fun resolveComposeTargets(
        defaultMailto: ResolvedEmailActivity?,
        mailtoActivities: List<ResolvedEmailActivity>,
        attachmentMime: String?,
        querySend: (packageName: String, action: String, mimeType: String) -> List<ResolvedEmailActivity>,
    ): List<EmailComposeTarget> = resolveComposeTargets(
        defaultMailto = defaultMailto,
        mailtoActivities = mailtoActivities,
        attachmentMimes = listOfNotNull(attachmentMime),
        querySend = querySend,
    )

    fun buildAttachmentSendSpec(
        payload: BuiltAgentFeedback,
        target: EmailComposeTarget,
        attachmentUris: List<String>,
    ): FeedbackSendIntentSpec {
        require(attachmentUris.isNotEmpty()) { "attachmentUris must not be empty" }
        val isMultiple = attachmentUris.size >= 2
        return FeedbackSendIntentSpec(
            action = if (isMultiple) ACTION_SEND_MULTIPLE else ACTION_SEND,
            packageName = target.packageName,
            className = target.activityName.takeIf { it.isNotBlank() },
            mimeType = target.mimeType.ifBlank { WILDCARD_MIME },
            recipients = listOf(payload.recipientEmail),
            subject = payload.subject,
            text = payload.body,
            streamUris = attachmentUris,
            clipLabel = if (isMultiple) CLIP_LABEL_MULTIPLE else CLIP_LABEL,
            grantReadUriPermission = true,
            hasSelector = false,
        )
    }

    fun buildAttachmentSendSpec(
        payload: BuiltAgentFeedback,
        target: EmailComposeTarget,
        attachmentUri: String,
    ): FeedbackSendIntentSpec = buildAttachmentSendSpec(
        payload = payload,
        target = target,
        attachmentUris = listOf(attachmentUri),
    )
}
