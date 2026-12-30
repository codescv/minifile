package com.minifile.explorer

import android.content.res.Configuration
import com.minifile.explorer.core.model.ThemeMode
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import javax.xml.parsers.DocumentBuilderFactory

/**
 * Guards against the Capacitor `BridgeActivity` dark-theme clobber bug where Capacitor's fallback
 * `AppTheme.NoActionBar` (`parent="Theme.AppCompat.NoActionBar"`) forced `prefers-color-scheme: dark`
 * to always evaluate to `true` on Android even when the OS was in Light Mode.
 */
class MainActivityThemeTest {

    @Test
    fun isNightUiModeExtractsNightBitAccurately() {
        assertFalse(MainActivity.isNightUiMode(Configuration.UI_MODE_NIGHT_NO))
        assertFalse(MainActivity.isNightUiMode(Configuration.UI_MODE_NIGHT_UNDEFINED))
        assertFalse(
            MainActivity.isNightUiMode(
                Configuration.UI_MODE_TYPE_NORMAL or Configuration.UI_MODE_NIGHT_NO,
            ),
        )
        assertTrue(MainActivity.isNightUiMode(Configuration.UI_MODE_NIGHT_YES))
        assertTrue(
            MainActivity.isNightUiMode(
                Configuration.UI_MODE_TYPE_NORMAL or Configuration.UI_MODE_NIGHT_YES,
            ),
        )
    }

    @Test
    fun resolveEffectiveDarkThemeHonorsExplicitAndSystemModes() {
        val lightUi = Configuration.UI_MODE_TYPE_NORMAL or Configuration.UI_MODE_NIGHT_NO
        val darkUi = Configuration.UI_MODE_TYPE_NORMAL or Configuration.UI_MODE_NIGHT_YES

        assertFalse(MainActivity.resolveEffectiveDarkTheme(ThemeMode.SYSTEM, lightUi))
        assertTrue(MainActivity.resolveEffectiveDarkTheme(ThemeMode.SYSTEM, darkUi))

        assertFalse(MainActivity.resolveEffectiveDarkTheme(ThemeMode.LIGHT, lightUi))
        assertFalse(MainActivity.resolveEffectiveDarkTheme(ThemeMode.LIGHT, darkUi))

        assertTrue(MainActivity.resolveEffectiveDarkTheme(ThemeMode.DARK, lightUi))
        assertTrue(MainActivity.resolveEffectiveDarkTheme(ThemeMode.DARK, darkUi))
    }

    @Test
    fun buildSystemThemeSyncScriptUpdatesWindowFlagAndInvokesCallback() {
        val lightJs = MainActivity.buildSystemThemeSyncScript(false)
        assertTrue(lightJs.contains("window.__minifileNativeSystemDark=false;"))
        assertTrue(lightJs.contains("window.__minifileOnNativeSystemDarkChange(false)"))

        val darkJs = MainActivity.buildSystemThemeSyncScript(true)
        assertTrue(darkJs.contains("window.__minifileNativeSystemDark=true;"))
        assertTrue(darkJs.contains("window.__minifileOnNativeSystemDarkChange(true)"))
    }

    @Test
    fun themesXmlOverridesCapacitorAppThemeNoActionBarWithDayNightTheme() {
        var dir: File? = File(System.getProperty("user.dir") ?: ".").canonicalFile
        var themesFile: File? = null
        while (dir != null) {
            val candidate = File(dir, "src/main/res/values/themes.xml")
            if (candidate.isFile) {
                themesFile = candidate
                break
            }
            val nested = File(dir, "packages/host-android/android/app/src/main/res/values/themes.xml")
            if (nested.isFile) {
                themesFile = nested
                break
            }
            dir = dir.parentFile
        }
        assertNotNull("Could not locate res/values/themes.xml", themesFile)

        val doc = DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(themesFile!!)
        val styles = doc.getElementsByTagName("style")
        val parentByName = mutableMapOf<String, String>()
        for (i in 0 until styles.length) {
            val el = styles.item(i) as org.w3c.dom.Element
            parentByName[el.getAttribute("name")] = el.getAttribute("parent")
        }

        val miniFileParent = parentByName["Theme.MiniFile"]
        assertEquals(
            "Theme.MiniFile must inherit from a DayNight theme",
            "Theme.AppCompat.DayNight.NoActionBar",
            miniFileParent,
        )

        val capParent = parentByName["AppTheme.NoActionBar"]
        assertNotNull(
            "AppTheme.NoActionBar must be overridden so BridgeActivity.onCreate() does not fall back to dark-only Theme.AppCompat.NoActionBar",
            capParent,
        )
        assertTrue(
            "AppTheme.NoActionBar must inherit Theme.MiniFile or a DayNight theme, got: $capParent",
            capParent == "Theme.MiniFile" || capParent!!.contains("DayNight"),
        )

        var forceDarkDisabled = false
        for (i in 0 until styles.length) {
            val el = styles.item(i) as org.w3c.dom.Element
            if (el.getAttribute("name") == "Theme.MiniFile") {
                val items = el.getElementsByTagName("item")
                for (j in 0 until items.length) {
                    val item = items.item(j) as org.w3c.dom.Element
                    if (item.getAttribute("name") == "android:forceDarkAllowed" &&
                        item.textContent.trim() == "false"
                    ) {
                        forceDarkDisabled = true
                    }
                }
            }
        }
        assertTrue(
            "Theme.MiniFile must set android:forceDarkAllowed=false to prevent OEM force-dark inversion",
            forceDarkDisabled,
        )
    }

    @Test
    fun capacitorConfigDisablesSystemBarsPluginSoMainActivityOwnsBars() {
        var dir: File? = File(System.getProperty("user.dir") ?: ".").canonicalFile
        var capConfig: File? = null
        while (dir != null) {
            val candidate = File(dir, "src/main/assets/capacitor.config.json")
            if (candidate.isFile) {
                capConfig = candidate
                break
            }
            val nested = File(dir, "packages/host-android/android/app/src/main/assets/capacitor.config.json")
            if (nested.isFile) {
                capConfig = nested
                break
            }
            dir = dir.parentFile
        }
        assertNotNull("Could not locate assets/capacitor.config.json", capConfig)
        val json = org.json.JSONObject(capConfig!!.readText(Charsets.UTF_8))
        val systemBars = json.getJSONObject("plugins").getJSONObject("SystemBars")
        assertTrue(
            "SystemBars plugin must be disabled so it does not clobber MainActivity bars on configChanges",
            systemBars.optBoolean("disabled", false),
        )
    }
}
