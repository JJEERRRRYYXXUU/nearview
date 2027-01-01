package local.nearview.viewer

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import java.io.File
import java.security.KeyStore
import java.security.MessageDigest
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import local.nearview.core.Device
import local.nearview.core.Peer
import local.nearview.core.PeerKey
import local.nearview.core.PeerRoute
import local.nearview.core.peerTarget
import local.nearview.core.validPeerPolicy
import local.nearview.core.reviewedPeer
import org.json.JSONArray
import org.json.JSONObject

/** Bind the ciphertext to its purpose and schema with authenticated data.
 * The same wrapping key must never make two record types interchangeable. */
internal object SealedRecord {
    private const val CIPHER = "AES/GCM/NoPadding"

    fun seal(key: SecretKey, name: String, value: ByteArray): ByteArray {
        require(value.size in 1..65_507)
        val cipher = Cipher.getInstance(CIPHER)
        cipher.init(Cipher.ENCRYPT_MODE, key)
        cipher.updateAAD(name.toByteArray())
        check(cipher.iv.size == 12)
        return byteArrayOf(1) + cipher.iv + cipher.doFinal(value)
    }

    fun open(key: SecretKey, name: String, bytes: ByteArray): ByteArray {
        require(bytes.size in 30..65_536 && bytes[0] == 1.toByte())
        return Cipher.getInstance(CIPHER).run {
            init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, bytes, 1, 12))
            updateAAD(name.toByteArray())
            doFinal(bytes, 13, bytes.size - 13)
        }
    }
}

/** The label and last measured path belong to the same encrypted peer
 * record as the pin. They are presentation data, never connection inputs. */
internal enum class HostPlatform(val field: String, val title: String) {
    MACOS("macos", "Mac"), WINDOWS("windows", "Windows PC"), LINUX("linux", "Linux PC"), UNKNOWN("unknown", "Computer");

    companion object {
        fun from(field: String?) = if (field == null) MACOS else entries.firstOrNull { it.field == field } ?: UNKNOWN
    }
}

internal data class SavedComputer(
    val label: String = HostPlatform.MACOS.title, val lastRoute: PeerRoute? = null,
    val platform: HostPlatform = HostPlatform.MACOS,
) {
    init { require(validLabel(label)) }
    companion object {
        fun validLabel(value: String) = value.isNotBlank() && value.codePointCount(0, value.length) <= 42 &&
            value.none { it.isISOControl() || Character.getType(it) == Character.FORMAT.toInt() } &&
            value.toByteArray().decodeToString() == value
    }
}

internal fun PeerRoute.title() = when (this) {
    PeerRoute.LAN -> "Wi-Fi"
    PeerRoute.DIRECT -> "Direct P2P"
    PeerRoute.RELAY -> "Public Relay"
    PeerRoute.CUSTOM_RELAY -> "Custom Relay"
}

/** The Android Keystore holds a non-exportable wrapping key. P-256 and Ed25519 seeds
 * exist only in the native session and while sealing/opening the identity.
 * Only explicit pairing may create a new peer record. */
internal class Vault(private val context: Context) {
    private val keyStore by lazy { KeyStore.getInstance("AndroidKeyStore").apply { load(null) } }
    private fun file(name: String) = AtomicFile(File(context.noBackupFilesDir, name))

    private fun key(create: Boolean): SecretKey {
        (keyStore.getKey(ALIAS, null) as? SecretKey)?.let { return it }
        check(create && names.none { file(it).baseFile.exists() })
        val spec = KeyGenParameterSpec.Builder(
            ALIAS, KeyProperties.PURPOSE_DECRYPT or KeyProperties.PURPOSE_ENCRYPT,
        ).setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setRandomizedEncryptionRequired(true)
            .setKeySize(256)
            .build()
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
            init(spec)
            generateKey()
        }
    }

    private fun read(name: String): ByteArray? {
        val target = file(name)
        val bytes = try { target.readFully() } catch (e: java.io.FileNotFoundException) {
            if (target.baseFile.exists()) throw e
            return null
        }
        return SealedRecord.open(key(false), name, bytes)
    }

    private fun save(name: String, value: ByteArray) {
        try {
            val encrypted = SealedRecord.seal(key(name == IDENTITY), name, value)
            val target = file(name)
            val stream = target.startWrite()
            try {
                stream.write(encrypted)
                target.finishWrite(stream)
            } catch (e: Exception) {
                target.failWrite(stream)
                throw e
            }
            // A successful return from AtomicFile alone does not prove a
            // rename succeeded. Confirm before showing a new pin or macro.
            val verified = checkNotNull(read(name))
            try {
                check(MessageDigest.isEqual(verified, value))
            } finally {
                verified.fill(0)
            }
        } finally {
            value.fill(0)
        }
    }

    @Synchronized fun device(): Device {
        val record = read(IDENTITY)
        if (record != null) {
            try { return Device.restore(record) } finally { record.fill(0) }
        }
        // A partial restore or unreadable record must never silently replace a pin.
        check(read(PEER) == null)
        key(true) // Reject a missing keystore before creating any secret.
        val created = Device.generate()
        try {
            save(IDENTITY, created.recordForKeystore())
            return created
        } catch (e: Exception) {
            created.close()
            throw e
        }
    }

    @Synchronized fun endpointKey(): PeerKey {
        val record = read(ENDPOINT)
        if (record != null) {
            try { return PeerKey.restore(record) } finally { record.fill(0) }
        }
        // A partial restore must never rotate a trusted endpoint.
        check(peer()?.direct != true)
        val key = PeerKey.generate()
        try {
            save(ENDPOINT, key.recordForKeystore())
            return key
        } catch (e: Exception) {
            key.close()
            throw e
        }
    }

    private fun validate(peer: Peer): Peer = if (peer.direct) {
        peerTarget(peer.address).also { require(it == peer) }
    } else reviewedPeer(peer.address, peer.port, peer.fingerprint)

    @Synchronized fun peer(): Peer? {
        val fields = read(PEER)?.let { JSONObject(it.decodeToString()) } ?: return null
        val port = fields.getInt("port")
        require(port in 1..65535)
        return validate(Peer(fields.getString("address"), port.toUShort(), fields.getString("pin")))
    }

    @Synchronized fun policy(): String {
        val fields = read(PEER)?.let { JSONObject(it.decodeToString()) } ?: return "auto"
        return fields.optString("policy", "auto").also { require(validPeerPolicy(it)) }
    }

    @Synchronized fun presentation(): SavedComputer {
        val fields = read(PEER)?.let { JSONObject(it.decodeToString()) } ?: return SavedComputer()
        val platform = HostPlatform.from(if (fields.has("host_platform")) fields.optString("host_platform") else null)
        val label = fields.optString("label", platform.title)
        val path = fields.optString("lastRoute")
        return SavedComputer(label, PeerRoute.entries.firstOrNull { it.name == path }, platform)
    }

    @Synchronized fun updatePresentation(peer: Peer, info: SavedComputer) {
        check(peer() == peer)
        writePeer(validate(peer), policy(), info)
    }

    // Replace only the exact enrollment the user reviewed. The previous
    // record survives a cancelled scan, a refused request or a failed write.
    @Synchronized fun remember(
        peer: Peer, policy: String = "auto", platform: HostPlatform = HostPlatform.MACOS, expected: Peer? = null,
    ): SavedComputer {
        check(peer() == expected)
        val previous = if (expected != null && expected.direct == peer.direct && expected.fingerprint == peer.fingerprint) {
            presentation()
        } else null
        val name = previous?.label?.takeUnless { it == previous.platform.title } ?: platform.title
        val info = SavedComputer(name, previous?.lastRoute, platform)
        writePeer(validate(peer), policy, info)
        return info
    }

    @Synchronized fun updatePolicy(peer: Peer, policy: String) {
        check(peer.direct && peer() == peer)
        writePeer(peer, policy, presentation())
    }

    private fun writePeer(validated: Peer, policy: String, info: SavedComputer = SavedComputer()) {
        require(validPeerPolicy(policy))
        if (validated.direct) check(file(ENDPOINT).baseFile.exists())
        val fields = JSONObject().put("address", validated.address)
            .put("port", validated.port.toInt()).put("pin", validated.fingerprint)
        fields.put("label", info.label).put("host_platform", info.platform.field)
        info.lastRoute?.let { fields.put("lastRoute", it.name) }
        if (validated.direct) fields.put("policy", policy)
        save(PEER, fields.toString().toByteArray())
    }

    @Synchronized fun forget() {
        file(PEER).delete()
        check(peer() == null)
    }

    @Synchronized fun macros(): List<Macro> = read(MACROS)?.let { decodeMacros(it.decodeToString()) }
        ?: Macro.defaults()

    @Synchronized fun update(macros: List<Macro>) = save(MACROS, encodeMacros(macros).toByteArray())

    @Synchronized fun reset() {
        names.forEach { file(it).delete() }
        check(names.none { file(it).baseFile.exists() })
        keyStore.deleteEntry(ALIAS)
        check(!keyStore.containsAlias(ALIAS))
    }

    private companion object {
        const val ALIAS = "nearview.viewer.storage.v1"
        const val IDENTITY = "identity.v1"
        const val PEER = "peer.v1"
        const val MACROS = "macros.v1"
        const val ENDPOINT = "endpoint.v3"
        val names = listOf(PEER, MACROS, IDENTITY, ENDPOINT)
    }
}

internal fun encodeMacros(macros: List<Macro>): String = JSONArray().apply {
    require(macros.size <= Macro.LIMIT)
    macros.forEach { macro ->
        put(JSONObject().put("name", macro.label).put("text", macro.text)
            .put("key", macro.key).put("mods", JSONArray(macro.mods)))
    }
}.toString()

internal fun decodeMacros(value: String): List<Macro> {
    val list = JSONArray(value)
    require(list.length() <= Macro.LIMIT)
    return List(list.length()) { index ->
        val item = list.getJSONObject(index)
        val mods = item.getJSONArray("mods")
        require(mods.length() <= 4)
        Macro(item.getString("name"), item.getString("text"), item.getInt("key"),
            List(mods.length()) { mods.getInt(it) })
    }
}
