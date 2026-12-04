package main

import (
	"encoding/json"
	"log"
	"net/http"
	"os"
)

func main() {
	// Читаем порт из переменной окружения PORT, по умолчанию используем 8080
	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}

	// Обработчик корневого маршрута /
	http.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		// Отсекаем любые пути кроме строгого / (в Go ServeMux / ловит все несовпавшие пути)
		if r.URL.Path != "/" {
			http.NotFound(w, r)
			return
		}
		// Возвращаем JSON-ответ со статусом сервиса
		w.Header().Set("Content-Type", "application/json")
		if err := json.NewEncoder(w).Encode(map[string]string{
			"status":  "ok",
			"service": "my-app",
		}); err != nil {
			log.Printf("Failed to encode root response: %v", err)
		}
	})

	// Обработчик health-check эндпоинта /health для smoke-тестов и Liveness/Readiness проб
	http.HandleFunc("/health", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusOK)
		if err := json.NewEncoder(w).Encode(map[string]string{
			"health": "healthy",
		}); err != nil {
			log.Printf("Failed to encode health response: %v", err)
		}
	})

	// Запускаем HTTP-сервер на указанном порту
	log.Printf("Starting HTTP server on :%s", port)
	if err := http.ListenAndServe(":"+port, nil); err != nil {
		log.Fatalf("HTTP server failed: %v", err)
	}
}
