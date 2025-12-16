# ChatBI Deployment Guide

This guide explains how to deploy ChatBI to a production server using Docker.

## Prerequisites

- Docker and Docker Compose installed on the server.
- Access to an AI Model API (e.g., DeepSeek, OpenAI, etc.).

## Installation Steps

1.  **Copy Files**: Upload the entire `ChatBI` project folder to your server.
2.  **Navigate to Deploy Directory**:
    ```bash
    cd ChatBI/deploy
    ```
3.  **Configure Environment**:
    - Copy the example environment file:
        ```bash
        cp .env.example .env
        ```
    - Edit `.env` and fill in your API Key and other settings:
        ```bash
        vim .env
        ```
4.  **Start the Service**:
    ```bash
    docker-compose up -d --build
    ```
    - The `--build` flag ensures the Docker image is built from the source.
    - `-d` runs the container in detached mode (background).

## Verification

- Check if the container is running:
    ```bash
    docker ps
    ```
- View logs:
    ```bash
    docker-compose logs -f
    ```
- Access the application:
    Open `http://<your-server-ip>:3001` in your browser.

## Data Persistence

- Application data (like connection configurations) is stored in the `deploy/data` directory.
- Ensure this directory is backed up if needed.

## Updating

1.  Pull the latest code (if using git).
2.  Rebuild and restart:
    ```bash
    docker-compose down
    docker-compose up -d --build
    ```
