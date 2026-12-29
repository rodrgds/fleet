# A static binary and its files; nothing else is in the image.
FROM scratch
COPY rgo /rgo
COPY static /static
ENV RGO_STATIC=/static
ENTRYPOINT ["/rgo"]
