FROM ruby:3.2-slim

WORKDIR /app

COPY server.rb ./
COPY public ./public

ENV PORT=8080
EXPOSE 8080

CMD ["ruby", "server.rb"]
