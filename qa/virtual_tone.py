"""Non-musical diagnostic carrier with pauses to exercise speech processing."""
import os
import sys
import numpy as np

def tone(hz, android=False):
    x = np.arange(48000*6)/48000
    # Short bursts help distinguish a remote test input from stationary noise.
    # Independent rhythms avoid a correlated envelope in the echo canceller.
    rate = 5 if hz == 500 else 3
    phase = 2*np.pi*hz*x + 2.5*np.sin(2*np.pi*rate*x) + .41*np.sin(2*np.pi*(rate+1)*x)
    burst = 0.375 if hz == 500 else 0.5
    envelope = (0.62 + .21*np.cos(2*np.pi*(rate+2)*x) + .13*np.sin(2*np.pi*11*x))
    envelope *= np.clip((burst-.042-x%burst)*50,0,1)*np.clip((x%burst)*55,0,1)
    wave = np.sin(phase) + .22*np.sin(2*phase) + .11*np.sin(3*phase)
    if android:
        # Avoid loud harmonics after the phone's automatic input processing.
        phase = 2*np.pi*hz*x + 2.1*np.sin(2*np.pi*3*x) + .31*np.sin(2*np.pi*5*x)
        wave = np.sin(phase)
    return (23000*envelope*wave).astype('<i2').tobytes()

def speech_probe(hz):
    # Keep speech-processing active using an offline synthetic mic check.
    # The far-end meter still requires the original 500 Hz identification band.
    import io
    import subprocess
    import wave
    phrases = ('Stellar microphone test, one two three four five. Can you hear the Windows microphone? '
        'Repeat after me. The quick brown fox jumps over the lazy dog. Check the speaker, six seven eight nine.'
        if hz == 500 else 'Android microphone check. Seven, four, nine, two. '
        'This is the remote test input. Speak clearly and wait. The sound should remain present during video.')
    raw = subprocess.check_output(['espeak-ng', '--stdout', '-s', '160' if hz == 500 else '145',
                                   '-v', 'en' if hz == 500 else 'en-us', phrases])
    with wave.open(io.BytesIO(raw)) as f:
        if f.getnchannels()!=1 or f.getsampwidth()!=2:
            raise RuntimeError('Expected mono signed 16-bit speech')
        speech = np.frombuffer(f.readframes(f.getnframes()), '<i2').astype(float)/32768
        rate = f.getframerate()
    t = np.arange(int(len(speech)/rate*48000))/48000
    speech = np.interp(t*rate, np.arange(len(speech)), speech)
    envelope = np.interp(t, t[::480], np.array([np.std(speech[i:i+480])
        for i in range(0,len(t),480)]))
    gate = np.clip(envelope*9,.12,1.)
    phase = 2*np.pi*hz*t + 2.0*np.sin(2*np.pi*(5 if hz == 500 else 3)*t) + .48*np.sin(2*np.pi*9*t)
    # The voiced input and the identifier have a shared syllable envelope.
    out = .40*np.tanh(speech*4.5) + .54*gate*np.sin(phase)
    return (out*32000).astype('<i2').tobytes()


if __name__ == '__main__':
    hz = int(sys.argv[1])
    assert hz in (500,700)
    data = tone(hz, "--android" in sys.argv)
    if ((hz == 500 and os.environ.get('STELLAR_SPEECH_PROBE') == '1') or
            (hz == 700 and os.environ.get('STELLAR_ANDROID_SPEECH_PROBE') == '1')):
        sys.stdout.buffer.write(data[:48000*2])
        data = speech_probe(hz)
    try:
        while True:
            sys.stdout.buffer.write(data)
    except BrokenPipeError:
        os._exit(0)
