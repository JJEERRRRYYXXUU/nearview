package local.nearview.viewer

import javax.crypto.KeyGenerator
import org.junit.Assert.*
import org.junit.Test

/** Tests only the record format with ephemeral JVM keys. The Activity tests
 * independently require Android Keystore and refuse a software fallback. */
class RecordTest {
    @Test fun authenticatedStorageBindsEveryBlobToItsTypeAndWrappingKey() {
        val generator = KeyGenerator.getInstance("AES").apply { init(256) }
        val key = generator.generateKey()
        val bytes = "synthetic device record".toByteArray()
        val blob = SealedRecord.seal(key, "identity.v1", bytes)
        assertArrayEquals(bytes, SealedRecord.open(key, "identity.v1", blob))
        assertFalse(blob.contentEquals(SealedRecord.seal(key, "identity.v1", bytes)))
        assertThrows(Exception::class.java) { SealedRecord.open(key, "peer.v1", blob) }
        assertThrows(Exception::class.java) { SealedRecord.open(generator.generateKey(), "identity.v1", blob) }
        for (i in blob.indices) {
            val changed = blob.copyOf()
            changed[i] = (changed[i].toInt() xor 1).toByte()
            assertThrows(Exception::class.java) { SealedRecord.open(key, "identity.v1", changed) }
            assertThrows(Exception::class.java) { SealedRecord.open(key, "identity.v1", blob.copyOf(i)) }
        }
    }
}
