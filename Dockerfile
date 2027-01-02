FROM legionio/legion:latest
LABEL org.opencontainers.image.source="https://github.com/LegionIO/lex-transformer"

RUN mkdir /etc/legionio
RUN apk update && apk add build-base tzdata gcc git

COPY . ./
RUN gem install lex-transformer legion-data --no-document --no-prerelease
CMD ruby --yjit $(which legionio)
