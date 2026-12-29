package local.nearview.viewer

import android.security.keystore.KeyGenParameterSpec
import java.io.InputStream
import java.io.OutputStream
import java.security.Key
import java.security.KeyStoreSpi
import java.security.Provider
import java.security.SecureRandom
import java.security.Security
import java.security.cert.Certificate
import java.security.spec.AlgorithmParameterSpec
import java.util.Collections
import java.util.Date
import java.util.concurrent.ConcurrentHashMap
import javax.crypto.KeyGeneratorSpi
import javax.crypto.SecretKey
import javax.crypto.spec.SecretKeySpec

/** Test process only. Exercise the unmodified Activity, Vault, JCA ciphers,
 * Rust device and UniFFI with synthetic storage. No disk keystore, Android
 * test hook, networking or alternate production key path. */
class TestKeyStore : KeyStoreSpi() {
    companion object {
        private val keys = ConcurrentHashMap<String, SecretKey>()
        fun duringTest(action: () -> Unit) {
            val name = "AndroidKeyStore"
            check(Security.getProvider(name) == null)
            val provider = object : Provider(name, "1.0", "Ephemeral JVM test provider") {
                init {
                    put("KeyStore.AndroidKeyStore", TestKeyStore::class.java.name)
                    put("KeyGenerator.AES", Generator::class.java.name)
                }
            }
            check(Security.addProvider(provider) > 0)
            try {
                action()
            } finally {
                Security.removeProvider(name)
                keys.clear()
            }
        }
    }

    class Generator : KeyGeneratorSpi() {
        private lateinit var alias: String
        override fun engineInit(params: AlgorithmParameterSpec, random: SecureRandom?) {
            val spec = params as KeyGenParameterSpec
            check(spec.keySize == 256)
            alias = spec.keystoreAlias
        }
        override fun engineInit(size: Int, random: SecureRandom?) = error("Missing Android key spec")
        override fun engineInit(random: SecureRandom?) = error("Missing Android key spec")
        override fun engineGenerateKey(): SecretKey {
            val bytes = ByteArray(32).also { SecureRandom().nextBytes(it) }
            val key = SecretKeySpec(bytes, "AES")
            bytes.fill(0)
            check(keys.putIfAbsent(alias, key) == null)
            return key
        }
    }

    override fun engineLoad(stream: InputStream?, password: CharArray?) { check(stream == null) }
    override fun engineSize() = keys.size
    override fun engineAliases() = Collections.enumeration(keys.keys)
    override fun engineGetKey(alias: String, password: CharArray?): Key? = keys[alias]
    override fun engineContainsAlias(alias: String) = keys.containsKey(alias)
    override fun engineIsKeyEntry(alias: String) = keys.containsKey(alias)
    override fun engineDeleteEntry(alias: String) { keys.remove(alias) }
    override fun engineGetCreationDate(alias: String): Date? = null
    override fun engineIsCertificateEntry(alias: String) = false
    override fun engineGetCertificateChain(alias: String): Array<Certificate>? = null
    override fun engineGetCertificate(alias: String): Certificate? = null
    override fun engineGetCertificateAlias(cert: Certificate): String? = null
    override fun engineStore(stream: OutputStream?, password: CharArray?) = error("Never stored")
    override fun engineSetCertificateEntry(alias: String, cert: Certificate) = error("No certificates")
    override fun engineSetKeyEntry(alias: String, key: ByteArray, chain: Array<out Certificate>?) = error("Read only")
    override fun engineSetKeyEntry(alias: String, key: Key, password: CharArray?, chain: Array<out Certificate>?) =
        error("Read only")
}
