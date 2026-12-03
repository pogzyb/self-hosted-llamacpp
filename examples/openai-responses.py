from openai import OpenAI


if __name__ == "__main__":
    client = OpenAI(
        api_key="...",
        base_url="https://selfhostedllamacpp-proxy.<app-name>.westus3.azurecontainerapps.io/v1",
        default_headers={"X-API-KEY": "<proxy-api-key>"},
        timeout=120.0 # cold start timeout
    )
    response = client.responses.create(
        model="...",
        input="What year did the moon landing occur?"
    )
    print(response.output_text)