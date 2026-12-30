package ecc.stellar.qa;

import android.media.AudioRecord;
import android.os.Build;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;

/** Disposable x86_64 AVD only. Feed WebRTC at its recorder boundary.
 *  Never creates an audio stream and never exports recorded bytes.
 *  The real recorder must still open and produce frames on time. */
public final class TestMicrophone {
    private static long frame;
    private static int rate;
    private static short[] samples;

    private static synchronized int fill(AudioRecord input, ByteBuffer data, int bytes) {
        if (bytes <= 0) return bytes;
        if (!"ranchu".equals(Build.HARDWARE) && !"goldfish".equals(Build.HARDWARE)) {
            throw new IllegalStateException("Test emulator required");
        }
        if (!"x86_64".equals(Build.SUPPORTED_ABIS[0]) ||
            input.getAudioFormat() != android.media.AudioFormat.ENCODING_PCM_16BIT) {
            throw new IllegalStateException("Test microphone format mismatch");
        }
        if (rate != input.getSampleRate() || samples == null) {
            rate = input.getSampleRate();
            samples = new short[rate * 2];
            for (int n = 0; n < samples.length; n++) {
                double t = n / (double) rate;
                double z = t % .5;
                double p = Math.PI * 2;
                double ph = p*700*t + 2.5*Math.sin(p*3*t) + .41*Math.sin(p*4*t);
                double env = (.62+.21*Math.cos(p*5*t)+.13*Math.sin(p*11*t)) *
                    Math.max(0, Math.min(1, (.458-z)*50)) * Math.min(1, z*55);
                samples[n] = (short)(23000*env*(Math.sin(ph)+.22*Math.sin(2*ph)+.11*Math.sin(3*ph)));
            }
        }
        ByteBuffer out = data.duplicate().order(ByteOrder.LITTLE_ENDIAN);
        out.clear();
        int channels = input.getChannelCount();
        if (bytes % (2*channels) != 0) throw new IllegalStateException("Unexpected partial frame");
        for (int n = 0; n < bytes; n += channels*2) {
            short s = samples[(int)(frame++ % samples.length)];
            for (int ch = 0; ch < channels; ch++) out.putShort(s);
        }
        return bytes;
    }
    public static int read(AudioRecord input, ByteBuffer data, int size) {
        return fill(input, data, input.read(data, size));
    }
    public static int read(AudioRecord input, ByteBuffer data, int size, int mode) {
        return fill(input, data, input.read(data, size, mode));
    }
}
