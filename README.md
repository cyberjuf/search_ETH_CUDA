# search_ETH_CUDA

A CUDA program that searches for missing hexadecimal digits in a 32-byte
Ethereum private key when you know the positions of the missing digits and the
corresponding 20-byte Ethereum address.

Use this only to recover a wallet you own or are authorized to recover. The
program prints the recovered private key to the terminal. Keep it private and
never share it.

## Requirements

- CMake 3.18 or newer
- CUDA Toolkit 12.6 (or a compatible CUDA Toolkit)
- A CUDA-capable NVIDIA GPU and a supported host C++ compiler

CUDA 12.6 does not support host GCC versions newer than 13. On systems where
the default compiler is newer, point CMake at GCC 13 as shown below.

## Build

```sh
cmake -S . -B build \
  -DCMAKE_CUDA_COMPILER=/home/cyberjuf/cuda-12.6/bin/nvcc \
  -DCMAKE_CUDA_HOST_COMPILER=/usr/bin/g++-13
cmake --build build --config Release
```

The executable is `build/search_ETH` on Linux. If your CUDA Toolkit is
installed elsewhere, set `CMAKE_CUDA_COMPILER` to its `nvcc` path. You can
also omit both compiler options when your CUDA and host compiler are already
on the default search path and are compatible.

To build the CPU version directly:

```sh
g++ -std=c++14 -O3 -x c++ -o search_ETH_cpu src/search_ETH.cu
```

At startup, the program reports whether it is using the CPU or CUDA and, for
CUDA, prints the NVIDIA GPU model and compute capability. A CUDA build exits
with an error if no usable NVIDIA GPU is available.

## Run

```sh
./build/search_ETH
```

Use `--help` to see command line options. `-H PRIVATE_KEY` supplies the key
template and `-a ETH_ADDRESS` supplies the Ethereum address. If either option
is omitted, the program prompts for that input:

```sh
./build/search_ETH \
  -H '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abc??f' \
  -a '0x0123456789abcdef0123456789abcdef01234567'
```

Without `-H`, enter the private-key template when prompted. Use `?` for one
unknown hex digit. A `*` at the end of the template fills all remaining
positions up to 64 hex digits. For example:

```text
0123456789abcdef0123456789abcdef0123456789abcdef0123456789abc??f
```

```text
0123456789abcdef0123456789abcdef0123456789abcdef0123456789abc*
```

The program supports up to 15 missing digits, whether written with `?` or
expanded from `*`. The candidate count is `16^N`, where `N` is the number of
missing digits; searches can become impractical very quickly as `N` grows.
Large candidate totals are shown with `k`, `M`, `G`, or `T` suffixes followed
by the exact count in parentheses.
The address must be supplied as 40 hex characters, with an optional `0x`
prefix. During a search, the program reports elapsed time and an estimated
time remaining; the estimate updates as batches complete. Long estimates are
shown as scaled days, such as `416.07k d`, using `k`, `M`, `G`, or `T` suffixes.

## Notes

This is an experimental recovery utility. Verify the recovered key and its
address independently before relying on the result. This project does not
provide a CPU build through CMake.

## License

Distributed under the MIT License. See [LICENSE](LICENSE).
