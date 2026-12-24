package com.minifile.explorer.data

import com.minifile.explorer.core.icloud.ICloudServerBookmark
import com.minifile.explorer.core.model.Clock
import com.minifile.explorer.core.model.JsonValue
import com.minifile.explorer.core.model.KeyValueStore
import com.minifile.explorer.core.model.MiniJson
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.util.UUID

interface ICloudServersRepository {
    val servers: StateFlow<List<ICloudServerBookmark>>

    suspend fun add(bookmark: ICloudServerBookmark): ICloudServerBookmark
    suspend fun update(bookmark: ICloudServerBookmark)
    suspend fun remove(id: String)
    fun findById(id: String): ICloudServerBookmark?
}

/**
 * Stores non-secret [ICloudServerBookmark] metadata under `PREF_KEY = "icloud_servers"`.
 * Session cookies, trust tokens, and webservices live exclusively in `ICloudSecretStore`.
 */
class DefaultICloudServersRepository(
    private val store: KeyValueStore,
    private val clock: Clock = Clock.SYSTEM,
) : ICloudServersRepository {

    companion object {
        const val PREF_KEY = "icloud_servers"
    }

    private val lock = Any()
    private val _servers = MutableStateFlow(loadInitial())
    override val servers: StateFlow<List<ICloudServerBookmark>> = _servers.asStateFlow()

    private fun loadInitial(): List<ICloudServerBookmark> {
        val raw = store.getString(PREF_KEY, null) ?: return emptyList()
        val parsed = runCatching { MiniJson.parse(raw) }.getOrNull() as? JsonValue.Arr
            ?: return emptyList()
        return parsed.items.mapNotNull { (it as? JsonValue.Obj)?.let(ICloudServerBookmark::fromJson) }
    }

    private fun persistList(list: List<ICloudServerBookmark>) {
        val json = MiniJson.stringify(JsonValue.Arr(list.map { it.toJson() }))
        store.putString(PREF_KEY, json)
    }

    private fun sanitize(bookmark: ICloudServerBookmark, assignDefaults: Boolean): ICloudServerBookmark {
        val cleanId = bookmark.id.trim().ifEmpty { UUID.randomUUID().toString() }
        val cleanAppleId = bookmark.appleId.trim()
        val cleanName = bookmark.name.trim().ifEmpty { cleanAppleId.ifEmpty { "iCloud" } }
        val createdAt = if (assignDefaults && bookmark.createdAt <= 0L) clock.nowMs() else bookmark.createdAt
        return bookmark.copy(
            id = cleanId,
            name = cleanName,
            appleId = cleanAppleId,
            resolvedDomain = bookmark.resolvedDomain.trim(),
            dsid = bookmark.dsid.trim(),
            createdAt = createdAt,
        )
    }

    override suspend fun add(bookmark: ICloudServerBookmark): ICloudServerBookmark = synchronized(lock) {
        val created = sanitize(bookmark, assignDefaults = true)
        val existingIdx = _servers.value.indexOfFirst { it.id == created.id }
        val next = if (existingIdx >= 0) {
            _servers.value.toMutableList().apply { set(existingIdx, created) }
        } else {
            _servers.value + created
        }
        persistList(next)
        _servers.value = next
        created
    }

    override suspend fun update(bookmark: ICloudServerBookmark): Unit = synchronized(lock) {
        if (bookmark.id.isBlank()) return
        val normalized = sanitize(bookmark, assignDefaults = false)
        val next = _servers.value.map { if (it.id == normalized.id) normalized else it }
        persistList(next)
        _servers.value = next
    }

    override suspend fun remove(id: String): Unit = synchronized(lock) {
        val next = _servers.value.filterNot { it.id == id }
        persistList(next)
        _servers.value = next
    }

    override fun findById(id: String): ICloudServerBookmark? =
        _servers.value.firstOrNull { it.id == id }
}
