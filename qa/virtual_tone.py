"""Non-musical diagnostic carrier with pauses to exercise speech processing."""
import os
import sys
import numpy as np

def tone(hz):
    x = np.arange(48000*6)/48000
    # Short bursts help distinguish a remote test input from stationary noise.
    phase = 2*np.pi*hz*x + 2.1*np.sin(2*np.pi*3*x) + .31*np.sin(2*np.pi*5*x)
    envelope = (0.73 + 0.23*np.cos(2*np.pi*4*x))
    envelope *= np.clip((.45 - (x%0.5))*40,0,1)*np.clip((x%0.5)*50,0,1)
    return (22000*envelope*np.sin(phase)).astype('<i2').tobytes()

if __name__ == '__main__':
    hz = int(sys.argv[1])
    assert hz in (500,700)
    data = tone(hz)
    try:
        while True:
            sys.stdout.buffer.write(data)
    except BrokenPipeError:
        os._exit(0)
