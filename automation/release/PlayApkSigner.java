import com.android.apksig.ApkVerifier;
import java.io.File;
import java.security.MessageDigest;
import java.util.HexFormat;

final class PlayApkSigner {
    public static void main(String[] args) throws Exception {
        int sdk = Integer.parseInt(args[1]);
        ApkVerifier.Result result = new ApkVerifier.Builder(new File(args[0]))
            .setMinCheckedPlatformVersion(sdk)
            .setMaxCheckedPlatformVersion(sdk)
            .build()
            .verify();
        if (!result.isVerified() || result.getSignerCertificates().size() != 1) {
            throw new IllegalStateException("Expected one verified APK signing certificate");
        }
        byte[] certificate = result.getSignerCertificates().get(0).getEncoded();
        System.out.println(HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(certificate)));
    }
}
