package com.termrelay.android.core.storage

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import com.google.crypto.tink.subtle.Ed25519Sign
import java.io.IOException
import java.security.KeyStore
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

class PeerCredentials(context: Context) {
    private val preferences = context.applicationContext.getSharedPreferences("peer_identity", Context.MODE_PRIVATE)

    fun identity(): PeerIdentity {
        val existing = read("identity")
        if (existing != null) {
            val fields = existing.split(':', limit = 3)
            if (fields.size != 3) throw IOException("Unreadable device identity")
            return PeerIdentity(fields[0], fields[1], Ed25519Sign(decode(fields[2])))
        }
        val key = Ed25519Sign.KeyPair.newKeyPair()
        val id = UUID.randomUUID().toString()
        val publicKey = encode(key.publicKey)
        write("identity", "$id:$publicKey:${encode(key.privateKey)}")
        return PeerIdentity(id, publicKey, Ed25519Sign(key.privateKey))
    }

    fun credential(address: String): String? = read("credential:$address")

    fun saveCredential(address: String, credential: String) = write("credential:$address", credential)

    fun forgetCredential(address: String) {
        remove("credential:$address")
    }

    fun pending(scope: String): String? = read("pending:$scope")
    fun savePending(scope: String, id: String) = write("pending:$scope", id)
    fun clearPending(scope: String) = remove("pending:$scope")

    private fun remove(name: String) {
        if (!preferences.edit().remove(name).commit()) throw IOException("Could not remove peer state")
    }

    private fun read(name: String): String? {
        val packed = preferences.getString(name, null)?.split(':', limit = 2) ?: return null
        if (packed.size != 2) throw IOException("Unreadable peer credential")
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, decode(packed[0])))
        cipher.updateAAD(name.toByteArray())
        return cipher.doFinal(decode(packed[1])).toString(Charsets.UTF_8)
    }

    private fun write(name: String, value: String) {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key())
        cipher.updateAAD(name.toByteArray())
        val packed = "${encode(cipher.iv)}:${encode(cipher.doFinal(value.toByteArray()))}"
        if (!preferences.edit().putString(name, packed).commit()) throw IOException("Could not save device credential")
    }

    private fun key(): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey(KEY_ALIAS, null) as? SecretKey)?.let { return it }
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply {
            init(KeyGenParameterSpec.Builder(KEY_ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .build())
        }.generateKey()
    }

    private companion object {
        const val KEY_ALIAS = "termrelay-peer-v1"
    }
}

class PeerIdentity(val id: String, val publicKey: String, private val signer: Ed25519Sign) {
    fun sign(bytes: ByteArray): String = encode(signer.sign(bytes))
}

internal fun encode(bytes: ByteArray): String = Base64.encodeToString(bytes, Base64.NO_WRAP)
internal fun decode(value: String): ByteArray = Base64.decode(value, Base64.DEFAULT)
