// Independent oracle only. Run with Jackson core + dataformat-smile 2.19.2
// on the classpath, using a private scratch directory as the second argument.
import com.fasterxml.jackson.core.JsonToken;
import com.fasterxml.jackson.dataformat.smile.SmileFactory;
import com.fasterxml.jackson.dataformat.smile.SmileGenerator;
import com.fasterxml.jackson.dataformat.smile.SmileParser;
import java.io.ByteArrayOutputStream;
import java.math.BigDecimal;
import java.math.BigInteger;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Arrays;
import java.util.HexFormat;
import java.util.Random;

class smile_jackson {
    static SmileFactory factory(int mode) {
        return new SmileFactory()
            .configure(SmileParser.Feature.REQUIRE_HEADER, mode != 8)
            .configure(SmileGenerator.Feature.WRITE_HEADER, mode != 8)
            .configure(SmileGenerator.Feature.CHECK_SHARED_NAMES, mode == 8 || (mode & 1) != 0)
            .configure(SmileGenerator.Feature.CHECK_SHARED_STRING_VALUES, (mode & 2) != 0)
            .configure(SmileGenerator.Feature.ENCODE_BINARY_AS_7BIT, (mode & 4) == 0)
            .configure(SmileGenerator.Feature.WRITE_END_MARKER, mode != 8);
    }
    static byte[] document(int mode, boolean compact) throws Exception {
        ByteArrayOutputStream bytes = new ByteArrayOutputStream();
        try (SmileGenerator g = factory(mode).createGenerator(bytes)) {
            g.writeStartArray();
            g.writeNull(); g.writeBoolean(false); g.writeBoolean(true);
            g.writeString(""); g.writeString("Ω"); g.writeString("Ω");
            g.writeNumber(-16); g.writeNumber(15); g.writeNumber(-17); g.writeNumber(16);
            g.writeNumber(Integer.MIN_VALUE); g.writeNumber(Integer.MAX_VALUE);
            g.writeNumber(Long.MIN_VALUE); g.writeNumber(Long.MAX_VALUE);
            g.writeNumber(29.951f); g.writeNumber(-29.951d);
            g.writeNumber(new BigInteger("-12345678901234567890123456789012345678901234567890"));
            g.writeNumber(new BigDecimal("-1234567890123456789.1200"));
            g.writeNumber(new BigDecimal(BigInteger.ZERO, -17));
            g.writeNumber(new BigDecimal(BigInteger.ONE, 0));
            g.writeBinary(new byte[]{-1,-2,-3,-4,-5,-6,-7,-8});
            for (int i = 0; i < 2; i++) {
                g.writeStartObject(); g.writeStringField("", ""); g.writeStringField("id", "test");
                g.writeStringField("ä", "Ω"); g.writeEndObject();
            }
            if (!compact) {
                Random r = new Random(912346);
                for (int n : new int[]{1,2,31,32,33,55,56,57,63,64,65,66,128,256}) {
                    for (String text : new String[]{"K".repeat(n), "ü" + "x".repeat(n - 1)}) {
                        for (int i = 0; i < 2; i++) {
                            g.writeStartObject(); g.writeStringField(text, text); g.writeEndObject();
                        }
                    }
                }
                for (int n = 0; n < 35; n++) {
                    byte[] b = new byte[n]; r.nextBytes(b); g.writeBinary(b);
                    if (n > 0) {
                        g.writeNumber(new BigInteger(b));
                        g.writeNumber(new BigDecimal(new BigInteger(b), r.nextInt()));
                    }
                    g.writeNumber(r.nextInt()); g.writeNumber(r.nextLong());
                    g.writeNumber(Float.intBitsToFloat(r.nextInt()));
                    g.writeNumber(Double.longBitsToDouble(r.nextLong()));
                }
                for (int n : new int[]{223,224,225,255,256,257,8191,8192}) {
                    byte[] b = new byte[n]; r.nextBytes(b); g.writeBinary(b);
                }
                for (int scale : new int[]{Integer.MIN_VALUE, Integer.MAX_VALUE}) {
                    g.writeNumber(new BigDecimal(new BigInteger(2048, r).negate(), scale));
                }
                // Align the name and value tables. A reference cannot end in
                // FE/FF; at those slots the repeated text must be a literal.
                for (int n = 0; n < 2055; n++) {
                    for (int i = 0; i < 2; i++) {
                        g.writeStartObject(); g.writeStringField("key" + n, "value" + n); g.writeEndObject();
                    }
                }
            }
            g.writeEndArray();
        }
        return bytes.toByteArray();
    }
    static void verifyNative(Path path) throws Exception {
        try (SmileParser p = factory(1).createParser(path.toFile())) {
            if (p.nextToken() != JsonToken.START_ARRAY || p.nextToken() != JsonToken.VALUE_NUMBER_INT ||
                !p.getBigIntegerValue().equals(BigInteger.ONE.shiftLeft(128).subtract(BigInteger.ONE)) ||
                p.nextToken() != JsonToken.VALUE_NUMBER_INT || !p.getBigIntegerValue().equals(BigInteger.ONE.shiftLeft(127).negate()) ||
                p.nextToken() != JsonToken.VALUE_NUMBER_FLOAT || !p.getDecimalValue().equals(new BigDecimal("-12345.6700")) ||
                p.nextToken() != JsonToken.VALUE_EMBEDDED_OBJECT || !Arrays.equals(p.getBinaryValue(), new byte[]{-1,0,-2,1}) ||
                p.nextToken() != JsonToken.END_ARRAY || p.nextToken() != null) throw new AssertionError("Goose model");
        }
    }
    public static void main(String[] args) throws Exception {
        Path dir = Path.of(args[1]);
        if (args[0].equals("generate")) {
            System.out.println(HexFormat.of().formatHex(document(3, true)));
            for (int i = 0; i <= 8; i++) Files.write(dir.resolve("jackson" + i), document(i, false));
        } else if (args[0].equals("verify")) {
            verifyNative(dir.resolve("model"));
            for (int i = 0; i <= 8; i++) {
                byte[] actual = Files.readAllBytes(dir.resolve("goose" + i));
                int mismatch = Arrays.mismatch(document(i, false), actual);
                if (mismatch >= 0) throw new AssertionError("mode " + i + ", byte " + mismatch);
                try (SmileParser p = factory(i).createParser(actual)) {
                    if (p.nextToken() != JsonToken.START_ARRAY) throw new AssertionError(i);
                    while (p.nextToken() != null) p.finishToken();
                }
            }
            System.out.println("Jackson verified Goose model and 9 Smile profiles");
        } else throw new IllegalArgumentException(args[0]);
    }
}
