# Package the built plugin as a library image for Kubernetes image volumes.
FROM scratch
COPY dist/plugin.so /plugin.so
