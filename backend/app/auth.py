import json
import os
from datetime import datetime, timedelta, timezone

import bcrypt
from fastapi import Depends, HTTPException, status
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from jose import JWTError, jwt

from . import config

bearer_scheme = HTTPBearer()


def _hash_password(password: str) -> str:
    return bcrypt.hashpw(password.encode(), bcrypt.gensalt()).decode()


def _verify_password(password: str, hashed: str) -> bool:
    return bcrypt.checkpw(password.encode(), hashed.encode())


ALGORITHM = "HS256"
TOKEN_TTL = timedelta(days=30)


def _load_users() -> dict:
    if config.USERS_FILE.exists():
        return json.loads(config.USERS_FILE.read_text())
    return {}


def _save_users(users: dict) -> None:
    config.USERS_FILE.write_text(json.dumps(users, indent=2))
    config.USERS_FILE.chmod(0o600)


def ensure_admin_bootstrapped() -> None:
    """On first startup, create the admin user from env vars if none exists yet."""
    users = _load_users()
    if users:
        return
    username = os.environ.get("ADMIN_USERNAME")
    password = os.environ.get("ADMIN_PASSWORD")
    if not username or not password:
        return
    users[username] = {"password_hash": _hash_password(password)}
    _save_users(users)


def authenticate(username: str, password: str) -> bool:
    users = _load_users()
    user = users.get(username)
    if not user:
        return False
    return _verify_password(password, user["password_hash"])


def set_credentials(username: str, password: str, previous_username: str | None = None) -> None:
    users = _load_users()
    if previous_username and previous_username in users and previous_username != username:
        del users[previous_username]
    users[username] = {"password_hash": _hash_password(password)}
    _save_users(users)


def create_token(username: str) -> str:
    payload = {"sub": username, "exp": datetime.now(timezone.utc) + TOKEN_TTL}
    return jwt.encode(payload, config.get_jwt_secret(), algorithm=ALGORITHM)


def get_current_user(creds: HTTPAuthorizationCredentials = Depends(bearer_scheme)) -> str:
    try:
        payload = jwt.decode(creds.credentials, config.get_jwt_secret(), algorithms=[ALGORITHM])
        return payload["sub"]
    except JWTError:
        raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail="Invalid or expired token")
