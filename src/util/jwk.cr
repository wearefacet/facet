# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "base64"

module Facet
  module Util
    # Minimal DER/PEM encoders and JWK → SubjectPublicKeyInfo builders shared
    # by OIDC id_token verification and DPoP proof verification. The callers
    # keep their own JWK validation, error types, and claim policy — this
    # module only builds the public-key bytes both paths hand to `JWT.decode`.
    module Jwk
      extend self

      # SubjectPublicKeyInfo algorithm identifiers.
      # rsaEncryption OID = 1.2.840.113549.1.1.1
      RSA_PUBLIC_KEY_OID = Bytes[0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01]
      DER_NULL           = Bytes[0x05, 0x00]
      # id-ecPublicKey OID = 1.2.840.10045.2.1
      EC_PUBLIC_KEY_OID = Bytes[0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01]
      # prime256v1 OID = 1.2.840.10045.3.1.7
      P256_CURVE_OID = Bytes[0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07]

      # PEM-encoded SubjectPublicKeyInfo for an EC P-256 public key given
      # its raw coordinate bytes.
      def ec_public_key_pem(x_bytes : Bytes, y_bytes : Bytes) : String
        pem_encode_public_key(build_ec_public_key_der(x_bytes, y_bytes))
      end

      # PEM-encoded SubjectPublicKeyInfo for an RSA public key given its
      # big-endian modulus and exponent bytes.
      def rsa_public_key_pem(n : Bytes, e : Bytes) : String
        pem_encode_public_key(build_rsa_public_key_der(n, e))
      end

      # SubjectPublicKeyInfo DER for rsaEncryption:
      # SEQUENCE { SEQUENCE { OID, NULL }, BIT STRING }
      # where the bit string wraps SEQUENCE { INTEGER n, INTEGER e }.
      def build_rsa_public_key_der(n : Bytes, e : Bytes) : Bytes
        rsa_key = encode_der_sequence(encode_der_integer(n) + encode_der_integer(e))
        alg_id = encode_der_sequence(RSA_PUBLIC_KEY_OID + DER_NULL)
        bit_string = encode_der_bitstring(Bytes[0x00] + rsa_key)
        encode_der_sequence(alg_id + bit_string)
      end

      # SubjectPublicKeyInfo DER for EC P-256 (id-ecPublicKey + prime256v1)
      # from the raw x and y coordinate bytes.
      def build_ec_public_key_der(x_bytes : Bytes, y_bytes : Bytes) : Bytes
        # Uncompressed point: 0x04 || x || y
        point = Bytes.new(1 + x_bytes.size + y_bytes.size)
        point[0] = 0x04_u8
        x_bytes.copy_to(point + 1)
        y_bytes.copy_to(point + 1 + x_bytes.size)
        build_ec_spki(point)
      end

      def pem_encode_public_key(der : Bytes) : String
        b64 = Base64.strict_encode(der)
        lines = ["-----BEGIN PUBLIC KEY-----"]
        offset = 0
        while offset < b64.size
          line_length = Math.min(64, b64.size - offset)
          lines << b64[offset, line_length]
          offset += line_length
        end
        lines << "-----END PUBLIC KEY-----"
        lines.join("\n") + "\n"
      end

      private def build_ec_spki(point : Bytes) : Bytes
        alg_id_content = Bytes.new(EC_PUBLIC_KEY_OID.size + P256_CURVE_OID.size)
        EC_PUBLIC_KEY_OID.copy_to(alg_id_content)
        P256_CURVE_OID.copy_to(alg_id_content + EC_PUBLIC_KEY_OID.size)
        alg_id = encode_der_sequence(alg_id_content)

        bit_string_content = Bytes.new(1 + point.size)
        bit_string_content[0] = 0x00_u8
        point.copy_to(bit_string_content + 1)
        bit_string = encode_der_bitstring(bit_string_content)

        spki_content = Bytes.new(alg_id.size + bit_string.size)
        alg_id.copy_to(spki_content)
        bit_string.copy_to(spki_content + alg_id.size)
        encode_der_sequence(spki_content)
      end

      private def encode_der_integer(bytes : Bytes) : Bytes
        # Strip redundant leading zeros, then keep one when the value's
        # top bit is set (DER INTEGERs are signed).
        first = 0
        while first < bytes.size - 1 && bytes[first] == 0
          first += 1
        end
        content = bytes[first..]
        content = Bytes[0x00] + content if !content.empty? && (content[0] & 0x80) != 0
        encode_der_tlv(0x02, content)
      end

      private def encode_der_sequence(content : Bytes) : Bytes
        encode_der_tlv(0x30, content)
      end

      private def encode_der_bitstring(content : Bytes) : Bytes
        encode_der_tlv(0x03, content)
      end

      private def encode_der_tlv(tag : UInt8, content : Bytes) : Bytes
        length = content.size
        if length < 128
          result = Bytes.new(2 + length)
          result[0] = tag
          result[1] = length.to_u8
          content.copy_to(result + 2)
          return result
        end
        byte_count = 0
        temp = length
        while temp > 0
          byte_count += 1
          temp >>= 8
        end
        result = Bytes.new(1 + 1 + byte_count + length)
        result[0] = tag
        result[1] = (0x80 | byte_count).to_u8
        byte_count.times do |i|
          result[2 + byte_count - 1 - i] = (length & 0xFF).to_u8
          length >>= 8
        end
        content.copy_to(result + 2 + byte_count)
        result
      end
    end
  end
end
