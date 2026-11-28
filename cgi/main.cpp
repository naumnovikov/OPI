#include <libpq-fe.h>
#include <nlohmann/json.hpp>

#include <charconv>
#include <cstdint>
#include <cstdlib>
#include <initializer_list>
#include <iostream>
#include <memory>
#include <regex>
#include <stdexcept>
#include <string>
#include <string_view>

namespace {
using nlohmann::json;
using Connection = std::unique_ptr<PGconn, decltype(&PQfinish)>;
using Result = std::unique_ptr<PGresult, decltype(&PQclear)>;

struct HttpError {
    const char* status;
    const char* code;
    const char* message;
};

struct DatabaseError {
    std::string state;
};

struct PlaceBetRequest {
    std::string outcome_id;
    std::string amount;
    std::string odds;
    std::string request_id;
};

std::string_view environment(const char* name) {
    const char* value = std::getenv(name);
    return value ? value : "";
}

Connection connect() {
    const auto host = environment("APP_DB_HOST");
    const auto password = environment("APP_DB_PASSWORD");
    if (host.empty() || password.empty()) {
        throw std::runtime_error("CGI database configuration is incomplete");
    }

    const char* keys[] = {"host", "dbname", "user", "password", "connect_timeout", "application_name", nullptr};
    const char* values[] = {host.data(), "bookmaker", "lab_app", password.data(), "3", "opi-lab3", nullptr};
    Connection connection(PQconnectdbParams(keys, values, 0), PQfinish);
    if (!connection || PQstatus(connection.get()) != CONNECTION_OK) {
        throw HttpError{"503 Service Unavailable", "database_unavailable", "Сервер базы данных недоступен."};
    }
    return connection;
}

Result query(const Connection& connection, const char* sql, std::initializer_list<const char*> params = {}) {
    Result result(PQexecParams(connection.get(), sql, static_cast<int>(params.size()), nullptr,
                              params.begin(), nullptr, nullptr, 0), PQclear);
    if (!result || PQresultStatus(result.get()) != PGRES_TUPLES_OK) {
        const char* state = result ? PQresultErrorField(result.get(), PG_DIAG_SQLSTATE) : nullptr;
        throw DatabaseError{state ? state : "unknown"};
    }
    return result;
}

json overview(const Connection& connection) {
    const auto result = query(connection, R"SQL(
        SELECT jsonb_build_object(
            'account', (
                SELECT jsonb_build_object('balance', w.balance::text, 'maxStake', c.max_stake::text)
                FROM wallet.accounts AS w JOIN clients.clients AS c ON c.id = w.client_id
                WHERE w.client_id = 1
            ),
            'events', (
                SELECT COALESCE(jsonb_agg(jsonb_build_object(
                    'id', e.id::text, 'sport', e.sport, 'competition', e.competition,
                    'homeTeam', e.home_team, 'awayTeam', e.away_team, 'startsAt', e.starts_at,
                    'acceptingBets', m.status = 'open' AND e.starts_at > statement_timestamp(),
                    'outcomes', (
                        SELECT COALESCE(jsonb_agg(jsonb_build_object(
                            'id', o.id::text, 'label', o.label, 'odds', o.odds::text
                        ) ORDER BY o.position), '[]'::jsonb)
                        FROM line.outcomes AS o WHERE o.market_id = m.id
                    )
                ) ORDER BY e.starts_at, e.id), '[]'::jsonb)
                FROM line.events AS e JOIN line.markets AS m ON m.event_id = e.id
            ),
            'bets', (
                SELECT COALESCE(jsonb_agg(jsonb_build_object(
                    'id', b.id::text, 'event', e.home_team || ' — ' || e.away_team, 'outcome', o.label,
                    'amount', b.amount::text, 'odds', b.odds::text, 'createdAt', b.created_at
                ) ORDER BY b.id DESC), '[]'::jsonb)
                FROM (SELECT * FROM bets.bets WHERE client_id = 1 ORDER BY id DESC LIMIT 20) AS b
                JOIN line.outcomes AS o ON o.id = b.outcome_id
                JOIN line.markets AS m ON m.id = o.market_id
                JOIN line.events AS e ON e.id = m.event_id
            )
        )
    )SQL");

    auto data = json::parse(PQgetvalue(result.get(), 0, 0));
    if (data.at("account").is_null()) {
        throw std::runtime_error("demo account is missing");
    }
    return data;
}

PlaceBetRequest read_request() {
    const auto content_type = environment("CONTENT_TYPE");
    if (content_type.substr(0, content_type.find(';')) != "application/json") {
        throw HttpError{"415 Unsupported Media Type", "content_type", "Ожидается запрос в формате JSON."};
    }

    const auto length_text = environment("CONTENT_LENGTH");
    std::size_t length = 0;
    const auto length_end = length_text.data() + length_text.size();
    const auto parsed_length = std::from_chars(length_text.data(), length_end, length);
    if (parsed_length.ec != std::errc{} || parsed_length.ptr != length_end || length == 0) {
        throw HttpError{"400 Bad Request", "body_length", "Тело запроса отсутствует или неполное."};
    }
    if (length > 4096) {
        throw HttpError{"413 Content Too Large", "body_length", "Запрос слишком велик."};
    }

    std::string body(length, '\0');
    if (!std::cin.read(body.data(), static_cast<std::streamsize>(length))) {
        throw HttpError{"400 Bad Request", "body_length", "Тело запроса неполное."};
    }

    const auto data = json::parse(body, nullptr, false);
    if (!data.is_object() || data.size() != 4) {
        throw HttpError{"400 Bad Request", "invalid_json", "Ожидаются четыре поля заявки."};
    }
    for (const auto* name : {"outcomeId", "amount", "odds", "requestId"}) {
        if (!data.contains(name) || !data.at(name).is_string()) {
            throw HttpError{"422 Unprocessable Content", "invalid_field", "Поля заявки должны быть строками."};
        }
    }

    PlaceBetRequest request{data.at("outcomeId"), data.at("amount"), data.at("odds"), data.at("requestId")};
    std::int64_t outcome_id = 0;
    const auto outcome_end = request.outcome_id.data() + request.outcome_id.size();
    const auto parsed_id = std::from_chars(request.outcome_id.data(), outcome_end, outcome_id);
    if (parsed_id.ec != std::errc{} || parsed_id.ptr != outcome_end || outcome_id <= 0) {
        throw HttpError{"422 Unprocessable Content", "invalid_outcome", "Некорректный номер исхода."};
    }

    static const std::regex money(R"([0-9]{1,10}(\.[0-9]{1,2})?)");
    if (!std::regex_match(request.amount, money) || request.amount.find_first_of("123456789") == std::string::npos) {
        throw HttpError{"422 Unprocessable Content", "invalid_amount", "Введите положительную сумму с точностью до копеек."};
    }

    static const std::regex odds(R"([0-9]{1,3}\.[0-9]{2})");
    if (!std::regex_match(request.odds, odds)) {
        throw HttpError{"422 Unprocessable Content", "invalid_odds", "Некорректный коэффициент."};
    }

    static const std::regex uuid(R"([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})");
    if (!std::regex_match(request.request_id, uuid)) {
        throw HttpError{"422 Unprocessable Content", "invalid_request_id", "Некорректный идентификатор заявки."};
    }
    return request;
}

void respond(std::string_view status, const json& body) {
    std::cout << "Status: " << status << "\r\n"
              << "Content-Type: application/json; charset=utf-8\r\n"
              << "Cache-Control: no-store\r\n";
    if (status == "405 Method Not Allowed") {
        std::cout << "Allow: GET, POST\r\n";
    }
    std::cout << "\r\n" << body.dump() << '\n';
}

void respond(const HttpError& error) {
    respond(error.status, {{"code", error.code}, {"message", error.message}});
}

void respond(const DatabaseError& error) {
    if (error.state == "P1001") {
        respond({"409 Conflict", "insufficient_balance", "На учебном счёте недостаточно средств."});
    } else if (error.state == "P1002") {
        respond({"409 Conflict", "market_closed", "Приём ставок на этот матч закрыт."});
    } else if (error.state == "P1003") {
        respond({"409 Conflict", "odds_changed", "Коэффициент изменился. Выберите исход заново."});
    } else if (error.state == "P1004") {
        respond({"404 Not Found", "outcome_not_found", "Выбранный исход не найден."});
    } else if (error.state == "P1005") {
        respond({"403 Forbidden", "account_unavailable", "Учебный счёт недоступен для ставок."});
    } else if (error.state == "P1006") {
        respond({"422 Unprocessable Content", "stake_limit", "Сумма выше лимита на одну ставку."});
    } else if (error.state == "P1007") {
        respond({"409 Conflict", "reused_request_id", "Этот идентификатор уже использован для другой заявки."});
    } else if (error.state == "22023") {
        respond({"422 Unprocessable Content", "invalid_bet", "Проверьте сумму и коэффициент ставки."});
    } else {
        std::cerr << "PostgreSQL query failed, SQLSTATE=" << error.state << '\n';
        respond({"500 Internal Server Error", "database_error", "Не удалось выполнить операцию в базе данных."});
    }
}
}  // namespace

int main() {
    try {
        const auto method = environment("REQUEST_METHOD");
        if (method == "GET") {
            respond("200 OK", overview(connect()));
        } else if (method == "POST") {
            const auto request = read_request();
            const auto result = query(connect(), "SELECT bet_id, created FROM bets.place_single(1, $1, $2, $3, $4)",
                                      {request.outcome_id.c_str(), request.amount.c_str(), request.odds.c_str(), request.request_id.c_str()});
            const bool created = std::string_view(PQgetvalue(result.get(), 0, 1)) == "t";
            respond(created ? "201 Created" : "200 OK", {{"betId", PQgetvalue(result.get(), 0, 0)}, {"created", created}});
        } else {
            respond({"405 Method Not Allowed", "method", "Поддерживаются методы GET и POST."});
        }
    } catch (const HttpError& error) {
        if (std::string_view(error.code) == "database_unavailable") {
            std::cerr << "CGI could not connect to PostgreSQL\n";
        }
        respond(error);
    } catch (const DatabaseError& error) {
        respond(error);
    } catch (const std::exception&) {
        std::cerr << "CGI request failed unexpectedly\n";
        respond({"500 Internal Server Error", "server_error", "Не удалось обработать запрос."});
    }
}
