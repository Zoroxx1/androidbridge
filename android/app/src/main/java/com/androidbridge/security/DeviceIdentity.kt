package com.androidbridge.security

import android.content.Context
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Log
import java.io.ByteArrayInputStream
import java.math.BigInteger
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.Signature
import java.security.cert.X509Certificate
import java.security.spec.RSAKeyGenParameterSpec
import java.util.Calendar
import java.util.Locale
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import javax.net.ssl.KeyManagerFactory
import javax.net.ssl.SSLContext

/**
 * Per-device TLS identity.
 *
 * Every install generates its own RSA-2048 keypair and a self-signed X.509
 * certificate at runtime — no certificate and no private key is ever shipped in the
 * repository, the APK, or an update. The resulting PKCS#12 blob is written to
 * app-private storage wrapped in AES-256-GCM with a key held by the Android Keystore,
 * so the identity cannot be read off the device.
 *
 * The certificate's SHA-256 fingerprint is what the Mac pins in its Keychain during
 * the one-time pairing and re-verifies on every later connection.
 */
object DeviceIdentity {

    private const val TAG = "AndroidBridge/identity"
    private const val KEY_STORE = "AndroidKeyStore"
    private const val WRAP_KEY_ALIAS = "bridge_identity_wrap"
    private const val IDENTITY_FILE = "bridge_identity.p12"
    private const val PKCS12_PASSWORD = "androidbridge-identity"
    private const val COMMON_NAME = "AndroidBridge"
    private const val VALIDITY_DAYS = 3650

    private val lock = Any()

    @Volatile
    private var cachedContext: SSLContext? = null

    @Volatile
    private var cachedFingerprint: String? = null

    /** TLS context for the WebSocket server, or null on hard failure. */
    fun sslContext(context: Context): SSLContext? {
        cachedContext?.let { return it }
        synchronized(lock) {
            cachedContext?.let { return it }
            return try {
                val (keyPair, certificate) = loadOrCreateIdentity(context)

                val p12 = KeyStore.getInstance("PKCS12")
                p12.load(null, PKCS12_PASSWORD.toCharArray())
                p12.setKeyEntry(
                    "bridge",
                    keyPair.private,
                    PKCS12_PASSWORD.toCharArray(),
                    arrayOf(certificate),
                )

                val managers =
                    KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm())
                managers.init(p12, PKCS12_PASSWORD.toCharArray())

                // TLS 1.3 where the platform ships it (API 29+); Android 8.0–9 fall
                // back to their strongest available protocol rather than losing the link.
                val protocol =
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) "TLSv1.3" else "TLS"
                SSLContext.getInstance(protocol).apply {
                    init(managers.keyManagers, null, null)
                }.also { cachedContext = it }
            } catch (t: Throwable) {
                // Without TLS the server refuses to listen at all: cleartext is not
                // an option in this product.
                Log.e(TAG, "identity init failed", t)
                null
            }
        }
    }

    /**
     * SHA-256 of the certificate as uppercase hex pairs separated by colons.
     * The Mac pins exactly this string.
     */
    fun fingerprint(context: Context): String {
        cachedFingerprint?.let { return it }
        synchronized(lock) {
            cachedFingerprint?.let { return it }
            val certificate = loadOrCreateIdentity(context).second
            val digest = MessageDigest.getInstance("SHA-256").digest(certificate.encoded)
            return digest.joinToString(":") {
                String.format(Locale.US, "%02X", it)
            }.also { cachedFingerprint = it }
        }
    }

    // ------------------------------------------------------------ generation

    private fun loadOrCreateIdentity(context: Context): Pair<KeyPair, X509Certificate> {
        val file = context.filesDir.resolve(IDENTITY_FILE)
        if (file.exists()) {
            try {
                val keyStore = KeyStore.getInstance("PKCS12")
                keyStore.load(
                    ByteArrayInputStream(unwrap(file.readBytes())),
                    PKCS12_PASSWORD.toCharArray(),
                )
                val entry = keyStore.getEntry("bridge", null) as? KeyStore.PrivateKeyEntry
                val certificate = keyStore.getCertificate("bridge") as? X509Certificate
                if (entry != null && certificate != null) {
                    return Pair(KeyPair(certificate.publicKey, entry.privateKey), certificate)
                }
            } catch (t: Throwable) {
                Log.w(TAG, "stored identity unreadable, regenerating: ${t.message}")
            }
        }

        val identity = generateIdentity()
        file.writeBytes(wrap(serialize(identity)))
        return identity
    }

    private fun generateIdentity(): Pair<KeyPair, X509Certificate> {
        val keyPair = generateKeyPair()
        return Pair(keyPair, buildSelfSignedCertificate(keyPair))
    }

    private fun generateKeyPair(): KeyPair {
        // Generate an exportable RSA-2048 keypair so it can be placed into the
        // PKCS#12 store for KeyManagerFactory; at rest the serialized PKCS#12 blob
        // is wrapped in AES-256-GCM by an AndroidKeyStore key in wrap().
        val generator = KeyPairGenerator.getInstance("RSA")
        generator.initialize(RSAKeyGenParameterSpec(2048, RSAKeyGenParameterSpec.F4))
        return generator.generateKeyPair()
    }

    private fun serialize(identity: Pair<KeyPair, X509Certificate>): ByteArray {
        val keyStore = KeyStore.getInstance("PKCS12")
        keyStore.load(null, PKCS12_PASSWORD.toCharArray())
        keyStore.setKeyEntry(
            "bridge",
            identity.first.private,
            PKCS12_PASSWORD.toCharArray(),
            arrayOf(identity.second),
        )
        val out = java.io.ByteArrayOutputStream()
        keyStore.store(out, PKCS12_PASSWORD.toCharArray())
        return out.toByteArray()
    }

    // ------------------------------------------------- X.509 (self-signed)

    /**
     * Builds an RFC 5280 v3 self-signed certificate around the public key.
     *
     * `PublicKey.encoded` is already a DER SubjectPublicKeyInfo, so only the
     * TBSCertificate structure and the signature wrapper are assembled here. The
     * signature itself comes from the platform's SHA256withRSA engine.
     */
    private fun buildSelfSignedCertificate(keyPair: KeyPair): X509Certificate {
        val random = SecureRandom()
        val serialBytes = ByteArray(16).also { random.nextBytes(it) }
        serialBytes[0] = (serialBytes[0].toInt() and 0x7F).toByte()
        if (serialBytes[0].toInt() == 0) serialBytes[0] = 1
        val serial = BigInteger(1, serialBytes)

        // A name is SEQUENCE { SET { SEQUENCE { OID, value } } }; encodeName()
        // already returns the SET.
        val name = encodeName(COMMON_NAME)
        val algorithmId = der(SEQUENCE, OID_SHA256_WITH_RSA + der(NULL_TAG, ByteArray(0)))

        val now = Calendar.getInstance(Locale.US)
        val notBefore = (now.clone() as Calendar).apply { add(Calendar.DAY_OF_YEAR, -1) }
        val notAfter = (now.clone() as Calendar).apply { add(Calendar.DAY_OF_YEAR, VALIDITY_DAYS) }

        val tbs = der(
            SEQUENCE,
            der(0xA0, der(INTEGER, byteArrayOf(0x02))) +            // [0] version v3
                der(INTEGER, serial.toByteArray()) +
                algorithmId +
                der(SEQUENCE, name) +                               // issuer (self-signed)
                der(
                    SEQUENCE,
                    der(UTC_TIME, utcTime(notBefore)) + der(UTC_TIME, utcTime(notAfter)),
                ) +
                der(SEQUENCE, name) +                               // subject
                keyPair.public.encoded +                            // SubjectPublicKeyInfo
                der(0xA3, extensions()),                            // [3] extensions
        )

        val signer = Signature.getInstance("SHA256withRSA")
        signer.initSign(keyPair.private)
        signer.update(tbs)
        val signature = signer.sign()

        val certificateDer = der(
            SEQUENCE,
            tbs + algorithmId + der(BIT_STRING, byteArrayOf(0x00) + signature),
        )

        val factory = java.security.cert.CertificateFactory.getInstance("X.509")
        return factory.generateCertificate(ByteArrayInputStream(certificateDer)) as X509Certificate
    }

    /** basicConstraints (CA:FALSE) and keyUsage (digitalSignature | keyEncipherment). */
    private fun extensions(): ByteArray {
        val basicConstraints = der(
            SEQUENCE,
            oid(2, 5, 29, 19) +
                der(BOOLEAN, byteArrayOf(0xFF.toByte())) +
                der(OCTET_STRING, der(SEQUENCE, ByteArray(0))),
        )
        val keyUsage = der(
            SEQUENCE,
            oid(2, 5, 29, 15) +
                der(BOOLEAN, byteArrayOf(0xFF.toByte())) +
                der(OCTET_STRING, der(BIT_STRING, byteArrayOf(0x05, 0xA0.toByte()))),
        )
        return der(SEQUENCE, basicConstraints + keyUsage)
    }

    private fun encodeName(commonName: String): ByteArray {
        val attribute = der(
            SEQUENCE,
            oid(2, 5, 4, 3) + der(UTF8_STRING, commonName.toByteArray(Charsets.UTF_8)),
        )
        return der(SET, attribute)
    }

    private fun utcTime(calendar: Calendar): ByteArray = String.format(
        Locale.US,
        "%02d%02d%02d%02d%02d%02dZ",
        calendar.get(Calendar.YEAR) % 100,
        calendar.get(Calendar.MONTH) + 1,
        calendar.get(Calendar.DAY_OF_MONTH),
        calendar.get(Calendar.HOUR_OF_DAY),
        calendar.get(Calendar.MINUTE),
        calendar.get(Calendar.SECOND),
    ).toByteArray(Charsets.US_ASCII)

    // ------------------------------------------------------------- DER utils

    private const val SEQUENCE = 0x30
    private const val SET = 0x31
    private const val INTEGER = 0x02
    private const val BOOLEAN = 0x01
    private const val NULL_TAG = 0x05
    private const val OCTET_STRING = 0x04
    private const val BIT_STRING = 0x03
    private const val UTF8_STRING = 0x0C
    private const val UTC_TIME = 0x17

    /** 1.2.840.113549.1.1.11 — sha256WithRSAEncryption. */
    private val OID_SHA256_WITH_RSA = byteArrayOf(
        0x06.toByte(), 0x09.toByte(),
        0x2A.toByte(), 0x86.toByte(), 0x48.toByte(), 0x86.toByte(),
        0xF7.toByte(), 0x0D.toByte(), 0x01.toByte(), 0x01.toByte(), 0x0B.toByte(),
    )

    private fun der(tag: Int, body: ByteArray): ByteArray {
        val header = java.io.ByteArrayOutputStream()
        header.write(tag)
        header.write(encodeLength(body.size))
        return header.toByteArray() + body
    }

    private fun encodeLength(length: Int): ByteArray = when {
        length < 0x80 -> byteArrayOf(length.toByte())
        length < 0x100 -> byteArrayOf(0x81.toByte(), length.toByte())
        else -> byteArrayOf(
            0x82.toByte(),
            (length ushr 8).toByte(),
            length.toByte(),
        )
    }

    /** Encodes an OID from its arcs, e.g. oid(2, 5, 4, 3) -> 2.5.4.3. */
    private fun oid(vararg arcs: Int): ByteArray {
        val body = java.io.ByteArrayOutputStream()
        body.write(40 * arcs[0] + arcs[1])
        for (i in 2 until arcs.size) {
            var value = arcs[i]
            val group = ArrayDeque<Int>()
            group.addLast(value and 0x7F)
            value = value ushr 7
            while (value > 0) {
                group.addLast((value and 0x7F) or 0x80)
                value = value ushr 7
            }
            while (group.isNotEmpty()) body.write(group.removeLast())
        }
        return der(0x06, body.toByteArray())
    }

    // -------------------------------------------------- at-rest protection

    private fun wrap(plain: ByteArray): ByteArray {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, wrapKey())
        return cipher.iv + cipher.doFinal(plain)
    }

    private fun unwrap(payload: ByteArray): ByteArray {
        require(payload.size > 12) { "identity blob truncated" }
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(
            Cipher.DECRYPT_MODE,
            wrapKey(),
            GCMParameterSpec(128, payload.copyOfRange(0, 12)),
        )
        return cipher.doFinal(payload.copyOfRange(12, payload.size))
    }

    /**
     * The wrapping key lives in the Android Keystore and is not exportable — the
     * Cipher engine is given the key object directly, never its bytes.
     */
    private fun wrapKey(): SecretKey {
        val keyStore = KeyStore.getInstance(KEY_STORE).apply { load(null) }
        (keyStore.getEntry(WRAP_KEY_ALIAS, null) as? KeyStore.SecretKeyEntry)?.let {
            return it.secretKey
        }
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEY_STORE)
        generator.init(
            KeyGenParameterSpec.Builder(
                WRAP_KEY_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build(),
        )
        return generator.generateKey()
    }
}
