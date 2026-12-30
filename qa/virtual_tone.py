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

if __name__ == '__main__':
    hz = int(sys.argv[1])
    assert hz in (500,700)
    data = tone(hz, "--android" in sys.argv)
    try:
        while True:
            sys.stdout.buffer.write(data)
    except BrokenPipeError:
        os._exit(0)
