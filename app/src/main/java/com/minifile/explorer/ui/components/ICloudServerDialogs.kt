package com.minifile.explorer.ui.components

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Cloud
import androidx.compose.material.icons.filled.Phone
import androidx.compose.material.icons.filled.Security
import androidx.compose.material.icons.filled.Visibility
import androidx.compose.material.icons.filled.VisibilityOff
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.unit.dp
import com.minifile.explorer.core.i18n.Str
import com.minifile.explorer.core.icloud.ICloudPcsService
import com.minifile.explorer.core.icloud.ICloudRegion
import com.minifile.explorer.core.icloud.ICloudServerBookmark
import com.minifile.explorer.core.icloud.TrustedPhoneNumber
import com.minifile.explorer.data.icloud.ICloud2FAMode
import com.minifile.explorer.data.icloud.ICloudSignInState
import com.minifile.explorer.ui.i18n.LocalAppStrings

/**
 * Multi-step iCloud sign-in form (SRP credentials, 2FA push/SMS, `.cn` notice, ADP PCS approval).
 *
 * Security invariant (B2): Password and 6-digit 2FA inputs live strictly in local `remember` state
 * (NEVER `rememberSaveable` or `SavedStateHandle`) and are cleared on submit and dispose.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ICloudServerForm(
    initialDisplayName: String,
    initialAppleId: String,
    initialRegion: ICloudRegion,
    signInState: ICloudSignInState,
    onSignIn: (appleId: String, password: CharArray, displayName: String, region: ICloudRegion) -> Unit,
    onSubmit2FACode: (code: String) -> Unit,
    onResendPush: () -> Unit,
    onSwitchToSms: () -> Unit,
    onSelectSmsPhone: (TrustedPhoneNumber) -> Unit,
    onCancelSignIn: () -> Unit,
    appleIdReadOnly: Boolean = false,
) {
    val s = LocalAppStrings.current
    var displayName by remember(initialDisplayName) { mutableStateOf(initialDisplayName) }
    var appleId by remember(initialAppleId) { mutableStateOf(initialAppleId) }
    var password by remember { mutableStateOf("") }
    var showPassword by remember { mutableStateOf(false) }
    var region by remember(initialRegion) { mutableStateOf(initialRegion) }
    var twoFaCode by remember { mutableStateOf("") }

    DisposableEffect(Unit) {
        onDispose {
            password = ""
            twoFaCode = ""
        }
    }

    Column(
        verticalArrangement = Arrangement.spacedBy(10.dp),
        modifier = Modifier.fillMaxWidth(),
    ) {
        when (signInState) {
            is ICloudSignInState.SigningIn -> {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(vertical = 12.dp),
                ) {
                    CircularProgressIndicator(modifier = Modifier.size(22.dp), strokeWidth = 2.5.dp)
                    Text(
                        text = s[Str.ICLOUD_SIGNING_IN],
                        style = MaterialTheme.typography.bodyMedium,
                        modifier = Modifier.weight(1f),
                    )
                }
                OutlinedButton(
                    onClick = onCancelSignIn,
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Text(s[Str.CANCEL])
                }
            }

            is ICloudSignInState.Needs2FA -> {
                Text(
                    text = s[Str.ICLOUD_2FA_TITLE],
                    style = MaterialTheme.typography.titleSmall,
                    fontWeight = FontWeight.SemiBold,
                )

                if (signInState.regionSwitchedToChina) {
                    Surface(
                        shape = RoundedCornerShape(10.dp),
                        color = MaterialTheme.colorScheme.secondaryContainer,
                        modifier = Modifier.fillMaxWidth(),
                    ) {
                        Text(
                            text = s[Str.ICLOUD_2FA_CHINA_SWITCH_HINT],
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSecondaryContainer,
                            modifier = Modifier.padding(10.dp),
                        )
                    }
                }

                if (signInState.mode == ICloud2FAMode.SMS_PICK_PHONE) {
                    Text(
                        text = s[Str.ICLOUD_SELECT_PHONE],
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    for (phone in signInState.phones) {
                        Surface(
                            shape = RoundedCornerShape(10.dp),
                            color = MaterialTheme.colorScheme.surfaceContainerHighest,
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable(enabled = !signInState.busy) {
                                    twoFaCode = ""
                                    onSelectSmsPhone(phone)
                                },
                        ) {
                            ListItem(
                                leadingContent = { Icon(Icons.Filled.Phone, contentDescription = null) },
                                headlineContent = { Text(phone.displayLabel) },
                            )
                        }
                    }
                } else {
                    val hint = if (signInState.mode == ICloud2FAMode.SMS_CODE && signInState.maskedHint.isNotBlank()) {
                        s.format(Str.ICLOUD_2FA_SMS_HINT_FMT, signInState.maskedHint)
                    } else {
                        s[Str.ICLOUD_2FA_PUSH_HINT]
                    }
                    Text(
                        text = hint,
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )

                    OutlinedTextField(
                        value = twoFaCode,
                        onValueChange = { raw ->
                            val digits = raw.filter { it.isDigit() }.take(6)
                            twoFaCode = digits
                        },
                        label = { Text(s[Str.ICLOUD_2FA_CODE]) },
                        singleLine = true,
                        enabled = !signInState.busy,
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                        modifier = Modifier.fillMaxWidth(),
                    )

                    Button(
                        onClick = {
                            val codeToSubmit = twoFaCode
                            twoFaCode = ""
                            onSubmit2FACode(codeToSubmit)
                        },
                        enabled = !signInState.busy && twoFaCode.length == 6,
                        modifier = Modifier.fillMaxWidth(),
                    ) {
                        if (signInState.busy) {
                            CircularProgressIndicator(
                                modifier = Modifier.size(18.dp),
                                strokeWidth = 2.dp,
                                color = MaterialTheme.colorScheme.onPrimary,
                            )
                            Spacer(Modifier.width(8.dp))
                        }
                        Text(s[Str.ICLOUD_VERIFY])
                    }

                    Row(
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        modifier = Modifier.fillMaxWidth(),
                    ) {
                        TextButton(
                            onClick = onResendPush,
                            enabled = !signInState.busy,
                            modifier = Modifier.weight(1f),
                        ) {
                            Text(s[Str.ICLOUD_RESEND_PUSH], maxLines = 1)
                        }
                        TextButton(
                            onClick = onSwitchToSms,
                            enabled = !signInState.busy,
                            modifier = Modifier.weight(1f),
                        ) {
                            Text(s[Str.ICLOUD_USE_SMS], maxLines = 1)
                        }
                    }
                }

                if (!signInState.errorMessage.isNullOrBlank()) {
                    Text(
                        text = signInState.errorMessage,
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.error,
                    )
                }

                OutlinedButton(
                    onClick = {
                        twoFaCode = ""
                        onCancelSignIn()
                    },
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Text(s[Str.CANCEL])
                }
            }

            is ICloudSignInState.NeedsPcsApproval -> {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    Icon(
                        imageVector = Icons.Filled.Security,
                        contentDescription = null,
                        tint = MaterialTheme.colorScheme.primary,
                    )
                    Text(
                        text = s[Str.ICLOUD_ADP_TITLE],
                        style = MaterialTheme.typography.titleSmall,
                        fontWeight = FontWeight.SemiBold,
                    )
                }
                Text(
                    text = s[Str.ICLOUD_ADP_DESC],
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                    modifier = Modifier.padding(vertical = 6.dp),
                ) {
                    CircularProgressIndicator(modifier = Modifier.size(20.dp), strokeWidth = 2.dp)
                    Text(
                        text = signInState.statusMessage,
                        style = MaterialTheme.typography.bodySmall,
                    )
                }
                if (signInState.canCancel) {
                    OutlinedButton(
                        onClick = onCancelSignIn,
                        modifier = Modifier.fillMaxWidth(),
                    ) {
                        Text(s[Str.CANCEL])
                    }
                }
            }

            is ICloudSignInState.Idle,
            is ICloudSignInState.Error,
            is ICloudSignInState.Success,
            -> {
                OutlinedTextField(
                    value = displayName,
                    onValueChange = { displayName = it },
                    label = { Text(s[Str.DISPLAY_NAME_OPTIONAL]) },
                    placeholder = { Text(s[Str.ICLOUD_DEFAULTS_TO_APPLE_ID]) },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )

                OutlinedTextField(
                    value = appleId,
                    onValueChange = { appleId = it },
                    label = { Text(s[Str.ICLOUD_APPLE_ID]) },
                    singleLine = true,
                    enabled = !appleIdReadOnly,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Email),
                    modifier = Modifier.fillMaxWidth(),
                )

                OutlinedTextField(
                    value = password,
                    onValueChange = { password = it },
                    label = { Text(s[Str.ICLOUD_PASSWORD]) },
                    singleLine = true,
                    visualTransformation = if (showPassword) VisualTransformation.None else PasswordVisualTransformation(),
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
                    trailingIcon = {
                        IconButton(onClick = { showPassword = !showPassword }) {
                            Icon(
                                imageVector = if (showPassword) Icons.Filled.VisibilityOff else Icons.Filled.Visibility,
                                contentDescription = if (showPassword) s[Str.HIDE_PASSWORD] else s[Str.SHOW_PASSWORD],
                            )
                        }
                    },
                    supportingText = { Text(s[Str.ICLOUD_PASSWORD_NOT_SAVED]) },
                    modifier = Modifier.fillMaxWidth(),
                )

                Text(
                    text = s[Str.ICLOUD_REGION],
                    style = MaterialTheme.typography.labelMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                val regions = listOf(
                    ICloudRegion.AUTO to s[Str.ICLOUD_REGION_AUTO],
                    ICloudRegion.GLOBAL to s[Str.ICLOUD_REGION_GLOBAL],
                    ICloudRegion.CHINA_MAINLAND to s[Str.ICLOUD_REGION_CHINA],
                )
                SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
                    regions.forEachIndexed { idx, (reg, label) ->
                        SegmentedButton(
                            selected = region == reg,
                            onClick = { region = reg },
                            shape = SegmentedButtonDefaults.itemShape(index = idx, count = regions.size),
                        ) {
                            Text(label, maxLines = 1)
                        }
                    }
                }

                if (signInState is ICloudSignInState.Error) {
                    Surface(
                        shape = RoundedCornerShape(10.dp),
                        color = MaterialTheme.colorScheme.errorContainer,
                        modifier = Modifier.fillMaxWidth(),
                    ) {
                        Text(
                            text = signInState.message,
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onErrorContainer,
                            modifier = Modifier.padding(10.dp),
                        )
                    }
                }

                Button(
                    onClick = {
                        val pwdChars = password.toCharArray()
                        password = ""
                        onSignIn(appleId.trim(), pwdChars, displayName.trim(), region)
                    },
                    enabled = appleId.isNotBlank() && password.isNotEmpty(),
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Icon(Icons.Filled.Cloud, contentDescription = null, modifier = Modifier.size(18.dp))
                    Spacer(Modifier.width(8.dp))
                    Text(s[Str.SIGN_IN])
                }
            }
        }
    }
}

@Composable
fun EditICloudServerDialog(
    bookmark: ICloudServerBookmark,
    startInReauthMode: Boolean,
    signInState: ICloudSignInState,
    onSaveMetadata: (ICloudServerBookmark) -> Unit,
    onRemove: () -> Unit,
    onStartReauth: (appleId: String, password: CharArray, displayName: String, region: ICloudRegion) -> Unit,
    onSubmit2FACode: (String) -> Unit,
    onResendPush: () -> Unit,
    onSwitchToSms: () -> Unit,
    onSelectSmsPhone: (TrustedPhoneNumber) -> Unit,
    onCancelSignIn: () -> Unit,
    onDismiss: () -> Unit,
) {
    val s = LocalAppStrings.current
    var reauthMode by remember(bookmark.id, startInReauthMode) { mutableStateOf(startInReauthMode) }
    var name by remember(bookmark.id) { mutableStateOf(bookmark.name) }
    var confirmRemove by remember { mutableStateOf(false) }

    if (confirmRemove) {
        AlertDialog(
            onDismissRequest = { confirmRemove = false },
            title = { Text(s[Str.ICLOUD_REMOVE_TITLE]) },
            text = { Text(s[Str.ICLOUD_REMOVE_DESC]) },
            confirmButton = {
                Button(
                    onClick = {
                        confirmRemove = false
                        onRemove()
                    },
                    colors = ButtonDefaults.buttonColors(
                        containerColor = MaterialTheme.colorScheme.error,
                        contentColor = MaterialTheme.colorScheme.onError,
                    ),
                ) {
                    Text(s[Str.REMOVE])
                }
            },
            dismissButton = {
                TextButton(onClick = { confirmRemove = false }) { Text(s[Str.CANCEL]) }
            },
        )
    }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = {
            Text(if (reauthMode) s[Str.ICLOUD_REAUTH_TITLE] else s[Str.EDIT_ICLOUD])
        },
        text = {
            Column(
                verticalArrangement = Arrangement.spacedBy(10.dp),
                modifier = Modifier
                    .fillMaxWidth()
                    .verticalScroll(rememberScrollState()),
            ) {
                Surface(
                    shape = RoundedCornerShape(10.dp),
                    color = MaterialTheme.colorScheme.surfaceContainerHighest,
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    val regionBadge = if (bookmark.isChinaMainland) " · CN" else ""
                    Text(
                        text = "${bookmark.appleId}$regionBadge",
                        style = MaterialTheme.typography.bodySmall,
                        fontFamily = FontFamily.Monospace,
                        modifier = Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
                    )
                }

                if (reauthMode) {
                    ICloudServerForm(
                        initialDisplayName = name,
                        initialAppleId = bookmark.appleId,
                        initialRegion = bookmark.region,
                        signInState = signInState,
                        onSignIn = onStartReauth,
                        onSubmit2FACode = onSubmit2FACode,
                        onResendPush = onResendPush,
                        onSwitchToSms = onSwitchToSms,
                        onSelectSmsPhone = onSelectSmsPhone,
                        onCancelSignIn = onCancelSignIn,
                        appleIdReadOnly = true,
                    )
                } else {
                    OutlinedTextField(
                        value = name,
                        onValueChange = { name = it },
                        label = { Text(s[Str.DISPLAY_NAME]) },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                    )
                    OutlinedButton(
                        onClick = { reauthMode = true },
                        modifier = Modifier.fillMaxWidth(),
                    ) {
                        Text(s[Str.ICLOUD_REAUTH_ACTION])
                    }
                    TextButton(
                        onClick = { confirmRemove = true },
                        colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error),
                        modifier = Modifier.fillMaxWidth(),
                    ) {
                        Text(s[Str.REMOVE_SERVER])
                    }
                }
            }
        },
        confirmButton = {
            if (!reauthMode) {
                Button(
                    onClick = {
                        onSaveMetadata(
                            bookmark.copy(
                                name = name.trim().ifEmpty { bookmark.appleId.ifEmpty { "iCloud" } },
                            ),
                        )
                    },
                ) {
                    Text(s[Str.SAVE])
                }
            }
        },
        dismissButton = {
            TextButton(
                onClick = {
                    if (reauthMode && !startInReauthMode) {
                        onCancelSignIn()
                        reauthMode = false
                    } else {
                        onDismiss()
                    }
                },
            ) {
                Text(if (reauthMode && !startInReauthMode) s[Str.BACK] else s[Str.CANCEL])
            }
        },
    )
}

@Composable
fun ICloudPcsApprovalDialog(
    bookmark: ICloudServerBookmark,
    service: ICloudPcsService,
    signInState: ICloudSignInState,
    onRetry: () -> Unit,
    onCancel: () -> Unit,
) {
    val s = LocalAppStrings.current
    AlertDialog(
        onDismissRequest = onCancel,
        icon = { Icon(Icons.Filled.Security, contentDescription = null) },
        title = { Text(s[Str.ICLOUD_ADP_TITLE]) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Text(
                    text = bookmark.name,
                    style = MaterialTheme.typography.labelLarge,
                    color = MaterialTheme.colorScheme.primary,
                )
                Text(
                    text = s[Str.ICLOUD_ADP_DESC],
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                when (signInState) {
                    is ICloudSignInState.NeedsPcsApproval -> {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(10.dp),
                        ) {
                            CircularProgressIndicator(modifier = Modifier.size(18.dp), strokeWidth = 2.dp)
                            Text(
                                text = signInState.statusMessage,
                                style = MaterialTheme.typography.bodySmall,
                            )
                        }
                    }

                    is ICloudSignInState.Error -> {
                        Surface(
                            shape = RoundedCornerShape(10.dp),
                            color = MaterialTheme.colorScheme.errorContainer,
                            modifier = Modifier.fillMaxWidth(),
                        ) {
                            Text(
                                text = signInState.message,
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onErrorContainer,
                                modifier = Modifier.padding(10.dp),
                            )
                        }
                    }

                    else -> {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(10.dp),
                        ) {
                            CircularProgressIndicator(modifier = Modifier.size(18.dp), strokeWidth = 2.dp)
                            Text(s[Str.ICLOUD_WAITING_APPROVAL], style = MaterialTheme.typography.bodySmall)
                        }
                    }
                }
            }
        },
        confirmButton = {
            if (signInState is ICloudSignInState.Error) {
                Button(onClick = onRetry) {
                    Text(s[Str.RETRY])
                }
            }
        },
        dismissButton = {
            TextButton(onClick = onCancel) {
                Text(s[Str.CANCEL])
            }
        },
    )
}
