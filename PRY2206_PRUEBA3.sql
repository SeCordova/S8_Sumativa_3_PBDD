SET SERVEROUTPUT ON;

CREATE OR REPLACE PROCEDURE pr_reg_error(
    p_nomsubprograma IN reg_errores.nomsubprograma%TYPE,
    p_msg            IN reg_errores.msg_error%TYPE
) IS
BEGIN
    INSERT INTO reg_errores(id_error, nomsubprograma, msg_error)
    VALUES (sq_error.NEXTVAL, p_nomsubprograma, p_msg);
EXCEPTION
    WHEN OTHERS THEN
        -- Si incluso falla el registro de errores, no detenemos la ejecución.
        NULL;
END;
/
SHOW ERRORS


-- 1: trigger para mantener total_consumo
CREATE OR REPLACE TRIGGER trg_total_consumos
AFTER INSERT OR UPDATE OR DELETE ON consumo
FOR EACH ROW
DECLARE
BEGIN
    IF INSERTING THEN
        MERGE INTO total_consumos tc
        USING (SELECT :NEW.id_huesped AS id_huesped, :NEW.monto AS monto FROM dual) s
        ON (tc.id_huesped = s.id_huesped)
        WHEN MATCHED THEN
            UPDATE SET tc.monto_consumos = tc.monto_consumos + s.monto
        WHEN NOT MATCHED THEN
            INSERT (id_huesped, monto_consumos) VALUES (s.id_huesped, s.monto);

    ELSIF UPDATING THEN
        UPDATE total_consumos
           SET monto_consumos = monto_consumos + (:NEW.monto - :OLD.monto)
         WHERE id_huesped = :NEW.id_huesped;

    ELSIF DELETING THEN
        UPDATE total_consumos
           SET monto_consumos = monto_consumos - :OLD.monto
         WHERE id_huesped = :OLD.id_huesped;
    END IF;

EXCEPTION
    WHEN OTHERS THEN
        pr_reg_error(
            'TRG_TOTAL_CONSUMOS',
            'Error en trigger. ID_HUESPED=' ||
            NVL(TO_CHAR(:NEW.id_huesped), TO_CHAR(:OLD.id_huesped)) ||
            ' - ' || SQLERRM
        );
END;
/
SHOW ERRORS

-- 2: package para tours
CREATE OR REPLACE PACKAGE pkg_tours IS
    g_monto_tours NUMBER := 0;

    FUNCTION fn_monto_tours(p_id_huesped IN NUMBER) RETURN NUMBER;
END pkg_tours;
/
SHOW ERRORS

CREATE OR REPLACE PACKAGE BODY pkg_tours IS
    FUNCTION fn_monto_tours(p_id_huesped IN NUMBER) RETURN NUMBER IS
        v_monto NUMBER := 0;
    BEGIN
        SELECT NVL(SUM(t.valor_tour * NVL(ht.num_personas, 0)), 0)
          INTO v_monto
          FROM huesped_tour ht
          JOIN tour t ON t.id_tour = ht.id_tour
         WHERE ht.id_huesped = p_id_huesped;

        g_monto_tours := NVL(v_monto, 0);
        RETURN g_monto_tours;

    EXCEPTION
        WHEN NO_DATA_FOUND THEN
            g_monto_tours := 0;
            RETURN 0;
        WHEN OTHERS THEN
            pr_reg_error('PKG_TOURS.FN_MONTO_TOURS',
                         'ID_HUESPED='||p_id_huesped||' - '||SQLERRM);
            g_monto_tours := 0;
            RETURN 0;
    END fn_monto_tours;
END pkg_tours;
/
SHOW ERRORS

-- 3:funcion para obtener agencia

CREATE OR REPLACE FUNCTION fn_agencia(p_id_huesped IN NUMBER)
RETURN VARCHAR2
IS
    v_agencia agencia.nom_agencia%TYPE;
BEGIN
    SELECT a.nom_agencia
      INTO v_agencia
      FROM huesped h
      LEFT JOIN agencia a ON a.id_agencia = h.id_agencia
     WHERE h.id_huesped = p_id_huesped;

    IF v_agencia IS NULL THEN
        RAISE NO_DATA_FOUND;
    END IF;

    RETURN v_agencia;

EXCEPTION
    WHEN OTHERS THEN
        pr_reg_error('FN_AGENCIA',
                     'ID_HUESPED='||p_id_huesped||' - '||SQLERRM);
        RETURN 'NO REGISTRA AGENCIA';
END;
/
SHOW ERRORS

-- 4:funcion para obtener consumos (desde TOTAL_CONSUMOS)

CREATE OR REPLACE FUNCTION fn_consumos(p_id_huesped IN NUMBER)
RETURN NUMBER
IS
    v_consumos total_consumos.monto_consumos%TYPE;
BEGIN
    SELECT monto_consumos
      INTO v_consumos
      FROM total_consumos
     WHERE id_huesped = p_id_huesped;

    RETURN NVL(v_consumos, 0);

EXCEPTION
    WHEN NO_DATA_FOUND THEN
        RETURN 0;
    WHEN OTHERS THEN
        pr_reg_error('FN_CONSUMOS',
                     'ID_HUESPED='||p_id_huesped||' - '||SQLERRM);
        RETURN 0;
END;
/
SHOW ERRORS


-- 5) PROCEDIMIENTO PRINCIPAL
-- Este procedimiento realiza el calculo de cobranza para los huespedes
-- que finalizan su estadía en la fecha indicada
-- Se considera que la fecha de salida corresponde a:
-- fecha de ingreso + cantidad de dias hospedados
-- Todos los montos se trabajan primero en dólares (USD)
-- y al final se convierten a pesos chilenos (CLP)
-- utilizando el valor del dolar recibido como parámetro
CREATE OR REPLACE PROCEDURE sp_cobranza_diaria(
    p_fecha_salida IN DATE,
    p_valor_dolar  IN NUMBER
) IS
    CURSOR c_res IS
        SELECT r.id_reserva, r.id_huesped, r.ingreso, r.estadia
          FROM reserva r
         WHERE TRUNC(r.ingreso + r.estadia) = TRUNC(p_fecha_salida);

    v_nombre             VARCHAR2(60);
    v_agencia            VARCHAR2(40);

    v_estadia            NUMBER;

    v_alojamiento_usd    NUMBER := 0;
    v_consumos_usd       NUMBER := 0;
    v_tours_usd          NUMBER := 0;

    v_capacidad          NUMBER := 0;
    v_valor_personas_usd NUMBER := 0;

    v_subtotal_usd       NUMBER := 0;
    v_pct_tramo          NUMBER := 0;
    v_desc_consumos_usd  NUMBER := 0;
    v_desc_agencia_usd   NUMBER := 0;

    v_total_usd          NUMBER := 0;

    -- CLP 
    v_alojamiento_clp    NUMBER;
    v_consumos_clp       NUMBER;
    v_tours_clp          NUMBER;
    v_subtotal_clp       NUMBER;
    v_desc_consumos_clp  NUMBER;
    v_desc_agencia_clp   NUMBER;
    v_total_clp          NUMBER;

BEGIN
    -- Limpieza previa 
    DELETE FROM detalle_diario_huespedes;
    DELETE FROM reg_errores;
    COMMIT;

    FOR r IN c_res LOOP
        v_estadia := r.estadia;

        -- Nombre huesped
        BEGIN
            SELECT h.nom_huesped || ' ' || h.appat_huesped || ' ' || h.apmat_huesped
              INTO v_nombre
              FROM huesped h
             WHERE h.id_huesped = r.id_huesped;
        EXCEPTION
            WHEN OTHERS THEN
                pr_reg_error('SP_COBRANZA_DIARIA.NOMBRE',
                             'ID_HUESPED='||r.id_huesped||' - '||SQLERRM);
                v_nombre := 'SIN NOMBRE';
        END;
        -- Agencia 
        v_agencia := fn_agencia(r.id_huesped);
        -- Consumos USD 
        v_consumos_usd := fn_consumos(r.id_huesped);
        -- Alojamiento USD
        BEGIN
            SELECT NVL(SUM((ha.valor_habitacion + ha.valor_minibar) * v_estadia), 0)
              INTO v_alojamiento_usd
              FROM detalle_reserva dr
              JOIN habitacion ha ON ha.id_habitacion = dr.id_habitacion
             WHERE dr.id_reserva = r.id_reserva;
        EXCEPTION
            WHEN OTHERS THEN
                pr_reg_error('SP_COBRANZA_DIARIA.ALOJAMIENTO',
                             'ID_RESERVA='||r.id_reserva||' - '||SQLERRM);
                v_alojamiento_usd := 0;
        END;

        -- Capacidad según tipo habitación (S=1, D=2, T=3, C=4)
        -- Si hay mas de una habitacion sumamos capacidade
        BEGIN
            SELECT NVL(SUM(
                       CASE UPPER(TRIM(ha.tipo_habitacion))
                           WHEN 'S' THEN 1
                           WHEN 'D' THEN 2
                           WHEN 'T' THEN 3
                           WHEN 'C' THEN 4
                           ELSE 0
                       END
                   ),0)
              INTO v_capacidad
              FROM detalle_reserva dr
              JOIN habitacion ha ON ha.id_habitacion = dr.id_habitacion
             WHERE dr.id_reserva = r.id_reserva;

            IF v_capacidad = 0 THEN
                -- Si no se pudo determinar lo registramos y dejamos 0
                pr_reg_error('SP_COBRANZA_DIARIA.CAPACIDAD',
                             'ID_RESERVA='||r.id_reserva||' - Capacidad no determinada');
            END IF;

        EXCEPTION
            WHEN OTHERS THEN
                pr_reg_error('SP_COBRANZA_DIARIA.CAPACIDAD',
                             'ID_RESERVA='||r.id_reserva||' - '||SQLERRM);
                v_capacidad := 0;
        END;
        
        -- Valor por personas:
        -- $35.000 CLP por persona, pero trabajando en USD:
        -- (35000 * capacidad) / valor_dolar
        IF p_valor_dolar IS NULL OR p_valor_dolar = 0 THEN
            pr_reg_error('SP_COBRANZA_DIARIA.VALOR_DOLAR',
                         'Valor dólar inválido: '||NVL(TO_CHAR(p_valor_dolar),'NULL'));
            v_valor_personas_usd := 0;
        ELSE
            v_valor_personas_usd := (35000 * v_capacidad) / p_valor_dolar;
        END IF;

        -- Subtotal USD 
        v_subtotal_usd := NVL(v_alojamiento_usd,0) + NVL(v_consumos_usd,0) + NVL(v_valor_personas_usd,0);

        -- Descuento consumos por tramo 
        BEGIN
            SELECT NVL(tc.pct, 0)
              INTO v_pct_tramo
              FROM tramos_consumos tc
             WHERE v_consumos_usd BETWEEN tc.vmin_tramo AND tc.vmax_tramo;

        EXCEPTION
            WHEN NO_DATA_FOUND THEN
                v_pct_tramo := 0;
            WHEN OTHERS THEN
                pr_reg_error('SP_COBRANZA_DIARIA.TRAMO_CONSUMOS',
                             'ID_HUESPED='||r.id_huesped||' - '||SQLERRM);
                v_pct_tramo := 0;
        END;

        v_desc_consumos_usd := NVL(v_consumos_usd,0) * NVL(v_pct_tramo,0);

        -- Descuento agencia 12% del subtotal solo si "Viajes Alberti"
        IF UPPER(TRIM(v_agencia)) = UPPER('Viajes Alberti') THEN
            v_desc_agencia_usd := v_subtotal_usd * 0.12;
        ELSE
            v_desc_agencia_usd := 0;
        END IF;
        -- Tours usd (package) se registra en detalle pero no se suma al total
        v_tours_usd := pkg_tours.fn_monto_tours(r.id_huesped);

        -- Total a pagar:  Subtotal - Descuentos aca no se suman los tour 
        v_total_usd := v_subtotal_usd - (NVL(v_desc_consumos_usd,0) + NVL(v_desc_agencia_usd,0));

        -- Convertir a clp y redondear a enteros
        v_alojamiento_clp   := ROUND(NVL(v_alojamiento_usd,0)   * p_valor_dolar);
        v_consumos_clp      := ROUND(NVL(v_consumos_usd,0)      * p_valor_dolar);
        v_tours_clp         := ROUND(NVL(v_tours_usd,0)         * p_valor_dolar);
        v_subtotal_clp      := ROUND(NVL(v_subtotal_usd,0)      * p_valor_dolar);
        v_desc_consumos_clp := ROUND(NVL(v_desc_consumos_usd,0) * p_valor_dolar);
        v_desc_agencia_clp  := ROUND(NVL(v_desc_agencia_usd,0)  * p_valor_dolar);
        v_total_clp         := ROUND(NVL(v_total_usd,0)         * p_valor_dolar);

        -- Insert en DETALLE_DIARIO_HUESPEDES
        BEGIN
            INSERT INTO detalle_diario_huespedes(
                id_huesped, nombre, agencia,
                alojamiento, consumos, tours,
                subtotal_pago, descuento_consumos, descuentos_agencia,
                total
            )
            VALUES(
                r.id_huesped, v_nombre, v_agencia,
                v_alojamiento_clp, v_consumos_clp, v_tours_clp,
                v_subtotal_clp, v_desc_consumos_clp, v_desc_agencia_clp,
                v_total_clp
            );
        EXCEPTION
            WHEN OTHERS THEN
                pr_reg_error('SP_COBRANZA_DIARIA.INSERT_DETALLE',
                             'ID_HUESPED='||r.id_huesped||' - '||SQLERRM);
        END;

    END LOOP;

    COMMIT;
END;
/
SHOW ERRORS


-- 6: bloque anonimo: Prueba trigger (Caso 1) + ejecución del proceso (Caso 2)
DECLARE
    v_next_id NUMBER;
BEGIN
    DBMS_OUTPUT.PUT_LINE('--- PRUEBA TRIGGER TOTAL_CONSUMOS ---');

    SELECT NVL(MAX(id_consumo),0) + 1 INTO v_next_id FROM consumo;

    INSERT INTO consumo(id_consumo, id_reserva, id_huesped, monto)
    VALUES (v_next_id, 1587, 340006, 150);

    DELETE FROM consumo WHERE id_consumo = 11473;

    UPDATE consumo
       SET monto = 95
     WHERE id_consumo = 10688;

    COMMIT;

    DBMS_OUTPUT.PUT_LINE('Trigger probado. Revisa TOTAL_CONSUMOS para los huespedes involucrados.');

    DBMS_OUTPUT.PUT_LINE('--- EJECUCIÓN PROCESO COBRANZA DIARIA ---');
    
    sp_cobranza_diaria(
        p_fecha_salida => TO_DATE('18/08/2021','DD/MM/YYYY'),
        p_valor_dolar  => 915
    );

    DBMS_OUTPUT.PUT_LINE('Proceso ejecutado. Revisa DETALLE_DIARIO_HUESPEDES y REG_ERRORES.');
END;
/