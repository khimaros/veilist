## install

### android (Obtainium)

add `https://github.com/khimaros/veilist` in Obtainium to track persistently signed `.apk` releases (`app-arm64-v8a-release.apk`).

### linux desktop (reap)

```sh
reap install github.com/khimaros/veilist
```

### manual

download the asset for your platform below and verify checksums:

```sh
sha256sum -c SHA256SUMS --ignore-missing
tar -xzf veilist-<version>-linux-x64.tar.gz
```

## quick start

```sh
# linux desktop (after reap install, or run ./veilist and ./install.sh from the extracted bundle)
veilist

# android: install app-arm64-v8a-release.apk, tap + to create a list, and share via link or qr code
```
