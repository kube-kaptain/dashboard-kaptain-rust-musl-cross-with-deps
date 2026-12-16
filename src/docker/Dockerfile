# image-rust-musl-cross with the dependencies of the dashboard's agent and
# api already inside it: their source, and for the build machine's own
# platform their compiled output too.
#
# Nothing is run here. Fetching and compiling happen before this build, in
# the preDockerPrepare hook, natively, inside the builder named below. This
# file only puts the results in place, so neither platform's image is built
# under emulation.
FROM ghcr.io/kube-kaptain/image/image-rust-musl-cross:1.100.0.2@sha256:6b42f8962b6b12f739ddaf4cd7600a3fd73ff9fbcfe7bd38211ee2867e48dfdd

# From here on cargo takes every crate from /vendor and stays off the network.
COPY cargo-config.toml /usr/local/cargo/config.toml

# The source of every crate either lock file names, and nothing else.
ADD vendor.tar /vendor/

# The manifests and lock files the dependencies were worked out from. The
# agent and the api carry copies, and theirs must say the same.
COPY deps/ /deps/

# What cargo built from those sources, in the folder it builds in. It is
# only there in the image for the platform the build machine runs natively.
# The other image gets the marker file and compiles the first time it is used.
ADD target.tar /target/
