FROM debian:bookworm-slim AS build

RUN apt-get update \
    && apt-get install -y --no-install-recommends g++ libpq-dev nlohmann-json3-dev \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /build
COPY cgi/main.cpp .
RUN g++ -std=c++17 -Wall -Wextra -Wpedantic -O2 -I/usr/include/postgresql \
    main.cpp -lpq -o bookmaker.cgi

FROM debian:bookworm-slim

RUN apt-get update \
    && apt-get install -y --no-install-recommends apache2 libpq5 \
    && rm -rf /var/lib/apt/lists/* \
    && a2enmod cgid headers \
    && rm -f /var/www/html/index.html

COPY apache/000-default.conf /etc/apache2/sites-available/000-default.conf
COPY --chmod=0644 frontend/index.html frontend/styles.css frontend/app.js /var/www/html/
COPY --chmod=0644 frontend/config/config.js /var/www/html/config/config.js
COPY --from=build /build/bookmaker.cgi /usr/lib/cgi-bin/bookmaker.cgi

EXPOSE 80
CMD ["apache2ctl", "-D", "FOREGROUND"]
