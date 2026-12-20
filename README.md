# wsl

Swift CLI for listing installed Apple container machines, browsing online WSL distributions, and installing a distribution as an OCI image and container machine.

## Requirements

- macOS 15 or newer
- Swift 6.2 or newer to build
- Apple `container` CLI and a running container system
- `curl` for downloads
- `unzip` for ZIP-based WSL packages

```sh
container system start
swift build -c release
```

## Usage

```sh
# Run the default container machine's shell
.build/release/wsl

# Run a command in the default machine
.build/release/wsl uname -a

# Run a named machine's shell
.build/release/wsl --distribution ubuntu-wsl
.build/release/wsl -d ubuntu-wsl

# Run a command in a named machine
.build/release/wsl --distribution ubuntu-wsl uname -a

# Update container system
.build/release/wsl --update

# Remove (unregister) a container machine
.build/release/wsl --unregister ubuntu-wsl

# Stop a container machine
.build/release/wsl --terminate ubuntu-wsl
.build/release/wsl -t ubuntu-wsl

# Set the default container machine
.build/release/wsl --set-default ubuntu-wsl
.build/release/wsl -s ubuntu-wsl

# Installed container machines
.build/release/wsl --list
.build/release/wsl -l

# Available WSL distributions from Microsoft's manifest
.build/release/wsl --list --online

# Install ARM64 Ubuntu; machine name defaults to the distro name
.build/release/wsl --install Ubuntu-26.04 --arch arm64

# Specify a machine name
.build/release/wsl --install Ubuntu-26.04 --name dev-ubuntu --arch arm64

# Create without booting
.build/release/wsl --install Ubuntu-26.04 --name dev-ubuntu --no-boot
```

The image is named from the distro's manifest name (lowercase, `:latest`). If that image is already installed, downloading and building are skipped and only the machine is created. The machine name is `--name` when provided, otherwise the distro name. If that machine name already exists, the command reports an error without creating another machine. If the newly installed machine is the only machine, it is set as default with `container machine set-default <name>`. Add `--no-boot` to create it without starting it.

`--arch` accepts `amd64` or `arm64` and defaults to `arm64`. Downloads show a progress bar, and image builds use `container build --progress auto`. Progress output is passed through directly to the terminal so its normal resize handling applies. Downloaded files are checked against the SHA-256 in Microsoft's manifest. `--update` runs `container --version`, `container system stop`, `/usr/local/bin/update-container.sh`, `container system start`, then `container --version`, stopping on the first failed command. With no arguments, the CLI runs `container machine run`. `--distribution <machine>` runs `container machine run -n <machine>`. Any remaining arguments are appended to that command.
