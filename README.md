<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="logo/redam-logo-dark.svg">
    <img src="logo/redam-logo.svg" alt="Redam" width="349">
  </picture>
</p>

<p align="center">Relational database management.</p>

This is simple application to manage relational databases.

## Installation

### Debian

**Latest:**
```bash
cd /tmp && curl -sLO https://raw.githubusercontent.com/redam-app/app/refs/heads/master/build/linux/redam.deb && sudo dpkg -i redam.deb
```

or

```bash
curl -sLO https://raw.githubusercontent.com/redam-app/app/refs/heads/master/build/linux/linux-x64 && chmod +x linux-x64 && mv linux-x64 redam
```

**Specific version:**
```bash
cd /tmp && curl -sLO https://raw.githubusercontent.com/redam-app/app/refs/tags/1.0.0/build/linux/redam.deb && sudo dpkg -i redam.deb
```

or

```bash
curl -sLO https://raw.githubusercontent.com/redam-app/app/refs/tags/1.0.0/build/linux/linux-x64 && chmod +x linux-x64 && mv linux-x64 redam
```

## Update

```bash
redam update           # update to the latest release
redam update --check   # only check whether a newer release exists
```

The update replaces the running installation with the same kind of file from the latest release: the Debian package
(run it with `sudo`), the platform binary or the Phar.

## Development

### CS-Fixer ###
```bash
composer fix
```

### PHPStan ###
```bash
composer ps
```

### Phar ###

**Install**
```bash
composer global require humbug/box
```
**Compile**
```bash
composer phar
```

### Binary ###

**Install**
```bash
composer global require phpacker/phpacker
```
**Compile**
```bash
composer bin
```

### Debian package ###

**Compile**
```bash
composer deb
```

## Release

Releases are built by the GitHub Actions workflow `Release` (`.github/workflows/release.yml`) in a `cosyses/ubuntu`
container, no local containers are needed. It raises the version, runs `composer build`, commits the built files,
tags the version, pushes and creates the GitHub release. Commit and push first, then start it with:

```bash
./release.sh [major|minor|patch] ["message"]   # default: patch, message: subject of the last commit
```

The script waits for the run and pulls the release commit afterwards. Without the script:
`gh workflow run release.yml --ref master -f bump=patch -f message="..."`.
