"""Ошибки сервисов. В ответе API code предназначен для программы, message для пользователя."""

from __future__ import annotations


class ServiceError(Exception):
    """Операция отклонена."""

    status_code = 400

    def __init__(self, code: str, message: str, *, status_code: int | None = None, **extra):
        super().__init__(message)
        self.code = code
        self.message = message
        self.extra = extra
        if status_code is not None:
            self.status_code = status_code


class NotFound(ServiceError):
    """Объект не найден."""

    status_code = 404


class Forbidden(ServiceError):
    """Операция запрещена."""

    status_code = 403


class Conflict(ServiceError):
    """Операция противоречит текущему состоянию."""

    status_code = 409
