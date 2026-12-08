import base64

from protocol import crypto


def test_node_info(client, node_key):
    response = client.get("/api/v1/node")
    assert response.status_code == 200
    body = response.json()
    assert base64.b64decode(body["node_public_key"]) == crypto.public_key_bytes(node_key)
    assert body["cert_validity_days"] == 7
    assert body["protocol_version"] == 1
    assert body["server_time"] > 1_700_000_000
